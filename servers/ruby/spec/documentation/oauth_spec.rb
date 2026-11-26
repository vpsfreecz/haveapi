require 'spec_helper'
require 'rack/test'

module DocumentationOAuthSpec
  User = Struct.new(:login)

  class Config < HaveAPI::Authentication::OAuth2::Config
    class << self
      attr_accessor :users, :lookups, :requests
    end

    def base_url
      'https://issuer.example'
    end

    def find_user_by_access_token(request, token)
      self.class.lookups << [@version, token]
      self.class.requests << { authorization: request.env['HTTP_AUTHORIZATION'],
                               custom: request.env['HTTP_X_HAVEAPI_OAUTH2_TOKEN'],
                               query: request.query_string, parameters: request.params.dup }
      self.class.users[[@version, token]]
    end
  end

  Provider = HaveAPI::Authentication::OAuth2.with_config(Config)

  class BasicProvider < HaveAPI::Authentication::Basic::Provider
    protected

    def find_user(_request, username, password)
      User.new('basic-reader') if username == 'basic-reader' && password == 'basic-password'
    end
  end

  class SharedSSOProvider
    def initialize
      @authorizations = %w[PRIVATE_ACCESS_TOKEN OTHER_ACCESS_TOKEN]
      @sso_active = true
    end

    def revoke(parameters)
      @authorizations.delete(parameters.fetch('token'))
      @sso_active = false if @authorizations.empty? || parameters['end_shared_session'] == '1'
      ''
    end

    def valid_token?(token)
      @authorizations.include?(token)
    end

    def fresh_authorization_identity
      'admin' if @sso_active
    end
  end
end

describe HaveAPI::DocumentationOAuth do
  api do
    define_resource(:Public) do
      version 1
      auth false
      define_action(:Index, superclass: HaveAPI::Actions::Default::Index) do
        output(:hash) { string :value }
        authorize { allow }
      end
    end
    define_resource(:Secret) do
      version 1
      desc 'ROLE_FILTERED_RESOURCE'
      auth true
      define_action(:Index, superclass: HaveAPI::Actions::Default::Index) do
        output(:hash) { string :value }
        authorize { |user| user&.login == 'admin' ? allow : deny }
        def exec
          { value: 'private' }
        end
      end
      define_action(:Create, superclass: HaveAPI::Actions::Default::Create) do
        input(:hash) { string :value }
        output(:hash) { string :value }
        authorize { |user| user&.login == 'admin' ? allow : deny }
      end
    end
  end

  let(:oauth_options) do
    { client_id: 'docs-client', client_secret: 'CLIENT_SECRET_NOT_FOR_HTML', session_secret: 's' * 64,
      redirect_uri: 'https://docs.example/api/_documentation/oauth/callback', scope: ['all'], session_lifetime: 1800 }
  end
  let(:transport) { instance_double(described_class::Transport) }
  let(:token_reply) { JSON.generate(access_token: 'PRIVATE_ACCESS_TOKEN', token_type: 'Bearer', expires_in: 3600, refresh_token: 'IGNORED_REFRESH') }
  let(:post_authenticated) { [] }
  let(:api_server) { build_api_server }

  def build_api_server(versions: [1, 2], basic: false)
    server = HaveAPI::Server.new(self.class::ApiModule)
    server.use_version(versions)
    server.default_version = 1
    server.auth_chain << DocumentationOAuthSpec::BasicProvider if basic
    server.auth_chain << DocumentationOAuthSpec::Provider
    server.documentation_oauth(**oauth_options)
    server.connect_hook(:post_authenticated) do |ret, user|
      post_authenticated << user&.login
      ret
    end
    server.mount('/api/')
    server
  end

  before do
    DocumentationOAuthSpec::Config.users = { [1, 'PRIVATE_ACCESS_TOKEN'] => DocumentationOAuthSpec::User.new('admin') }
    DocumentationOAuthSpec::Config.lookups = []
    DocumentationOAuthSpec::Config.requests = []
    allow(described_class::Transport).to receive(:new).and_return(transport)
    allow(transport).to receive(:post).and_return(token_reply)
  end

  def app
    api_server.app
  end

  def secret_action_path(name)
    actions = api_server.routes.fetch(1).fetch(:resources).fetch(self.class::ApiModule::Secret).fetch(:actions)
    actions.find { |action, _| action.name.split('::').last.downcase == name.to_s }.last
  end

  def begin_login(query = {})
    get 'https://docs.example/api/_documentation/oauth/login', { version: '1', resource: 'secret', fragment: 'root-secret-index' }.merge(query)
    expect(last_response.status).to eq(302)
    URI.decode_www_form(URI(last_response.location).query).to_h
  end

  def sign_in
    authorization = begin_login
    get 'https://docs.example/api/_documentation/oauth/callback', code: 'one-use-code', state: authorization.fetch('state')
    expect(last_response.status).to eq(303)
    authorization
  end

  it 'exchanges an opted-in preference and returns only a cosmetic cookie after valid success' do
    authorization = begin_login(theme: 'dark', theme_return: '1')
    expect(authorization).to include('theme' => 'dark', 'theme_return' => '1')
    get 'https://docs.example/api/_documentation/oauth/callback',
        code: 'one-use-code', state: authorization.fetch('state'), theme: 'auto'
    expect(last_response.status).to eq(303)
    expect(last_response.location).to eq('https://docs.example/api/v1/?resource=secret#root-secret-index')
    theme_cookie = Array(last_response.headers['set-cookie']).find { |cookie| cookie.start_with?('haveapi_docs_theme=') }
    expect(theme_cookie).to include('haveapi_docs_theme=auto', 'path=/api/', 'max-age=120', 'secure', 'samesite=lax')
    expect(theme_cookie).not_to include('domain=', 'httponly', 'PRIVATE', authorization.fetch('state'))
  end

  [nil, 'unknown'].each do |returned|
    it "retains the initial preference when the provider returns #{returned.inspect}" do
      authorization = begin_login(theme: 'dark', theme_return: '1')
      values = { code: 'one-use-code', state: authorization.fetch('state') }
      values[:theme] = returned if returned
      get 'https://docs.example/api/_documentation/oauth/callback', values
      expect(last_response.status).to eq(303)
      expect(cookie_headers).to include('haveapi_docs_theme=dark')
    end
  end

  it 'accepts old pending cookies and ignores response themes without the return capability' do
    authorization = begin_login
    expect(authorization.keys & %w[theme theme_return]).to be_empty
    get 'https://docs.example/api/_documentation/oauth/callback',
        code: 'one-use-code', state: authorization.fetch('state'), theme: 'dark'
    expect(last_response.status).to eq(303)
    expect(cookie_headers).not_to include('haveapi_docs_theme=dark')

    authorization = begin_login(theme: 'light')
    get 'https://docs.example/api/_documentation/oauth/callback',
        code: 'one-use-code', state: authorization.fetch('state'), theme: 'dark'
    expect(last_response.status).to eq(303)
    expect(cookie_headers).to include('haveapi_docs_theme=light')
  end

  it 'keeps return capability independent from the optional initial theme and retry appearance' do
    authorization = begin_login(theme_return: '1')
    expect(authorization).to include('theme_return' => '1')
    expect(authorization).not_to have_key('theme')
    get 'https://docs.example/api/_documentation/oauth/callback',
        code: 'one-use-code', state: authorization.fetch('state'), theme: 'dark'
    expect(last_response.status).to eq(303)
    expect(cookie_headers).to include('haveapi_docs_theme=dark')

    authorization = begin_login(theme: 'light')
    get 'https://docs.example/api/_documentation/oauth/callback', error: 'access_denied', state: authorization.fetch('state')
    expect(last_response.body).to include('theme=light')
    expect(last_response.body).not_to include('theme_return=')
  end

  it 'styles cancelled sign-in and retains validated return fields and initial theme for retry' do
    authorization = begin_login(theme: 'dark', theme_return: '1')
    get 'https://docs.example/api/_documentation/oauth/callback',
        error: 'access_denied', state: authorization.fetch('state'), theme: 'light'
    expect(last_response.status).to eq(400)
    expect(last_response.body).to include('data-docs-theme="dark"', '/css/documentation.css', '/js/documentation.js')
    retry_url = CGI.unescapeHTML(last_response.body[%r{href="(https://docs.example/api/_documentation/oauth/login[^"]*)"}, 1])
    expect(URI.decode_www_form(URI(retry_url).query).to_h)
      .to include('theme' => 'dark', 'theme_return' => '1', 'resource' => 'secret', 'fragment' => 'root-secret-index')
    expect(cookie_headers).not_to include('haveapi_docs_theme=light')
    expect(transport).not_to have_received(:post)
  end

  it 'does not accept callback themes on state or exchange failure and keeps strict duplicate handling' do
    ['state=invalid&theme=light', 'theme=light&theme=dark', 'theme[]=light'].each do |query|
      authorization = begin_login(theme: 'dark', theme_return: '1')
      state = query.start_with?('state=') ? '' : "&state=#{authorization.fetch('state')}"
      get "https://docs.example/api/_documentation/oauth/callback?code=one-use-code#{state}&#{query}"
      expect(last_response.status).to eq(400)
      expect(cookie_headers).not_to include('haveapi_docs_theme=light')
    end
    expect(transport).not_to have_received(:post)
    authorization = begin_login(theme: 'dark', theme_return: '1')
    allow(transport).to receive(:post).and_raise(described_class::Failure)
    get 'https://docs.example/api/_documentation/oauth/callback',
        code: 'one-use-code', state: authorization.fetch('state'), theme: 'light'
    expect(last_response.status).to eq(400)
    expect(cookie_headers).to include('haveapi_docs_theme=dark')
  end

  it 'localizes failed browser sign-in without saving a detected language or leaking the thread locale' do
    previous = ::I18n.locale
    get 'https://docs.example/api/_documentation/oauth/callback', {}, 'HTTP_ACCEPT_LANGUAGE' => 'cs-CZ'
    expect(last_response.status).to eq(400)
    expect(last_response.body).to include(::I18n.t('haveapi.documentation.oauth.sign_in_failed', locale: :cs))
    expect(cookie_headers).not_to include('haveapi.docs.locale')
    expect(::I18n.locale).to eq(previous)
  end

  it 'localizes expired-session notices after authentication resolves the API locale' do
    set_cookie 'haveapi.docs.locale=cs; path=/api/', URI('https://docs.example/api/')
    sign_in
    DocumentationOAuthSpec::Config.users = {}
    get 'https://docs.example/api/v1/'
    expect(last_response.status).to eq(200)
    expect(last_response.body).to include(::I18n.t('haveapi.documentation.oauth.session_ended', locale: :cs))
    expect(last_response.body).not_to include('PRIVATE_ACCESS_TOKEN')
  end

  def cookie_headers
    Array(last_response.headers['set-cookie']).join("\n")
  end

  def capture_controls
    controls = []
    allow(api_server.documentation_oauth).to receive(:controls).and_wrap_original do |method, *args|
      result = method.call(*args)
      controls << result
      result
    end
    controls
  end

  def session_csrf
    get 'https://docs.example/api/v1/'
    last_response.body[/name="csrf" value="([^"]+)"/, 1].tap { |value| expect(value).not_to be_nil }
  end

  def expect_switch_refused(cookie, query, body, origin: 'https://docs.example', headers: {})
    name, value = cookie
    post "https://docs.example/api/_documentation/oauth/logout#{query}", body,
         { 'HTTP_ORIGIN' => origin, 'CONTENT_TYPE' => 'application/x-www-form-urlencoded' }.merge(headers)
    expect(last_response.status).to eq(403)
    expect(last_response.headers).to include('Cache-Control' => 'private, no-store', 'Referrer-Policy' => 'no-referrer')
    expect(cookie_headers).to be_empty
    expect(rack_mock_session.cookie_jar.to_hash[name]).to eq(value)
    expect(transport).to have_received(:post).once
  end

  def expect_existing_session_after_failed_callback(cookie)
    name, value = cookie
    expect(last_response.status).to eq(400)
    expect(last_response.body).to include('Documentation sign-in failed', 'Try again')
    expect(cookie_headers).to include(name.sub(/_session\z/, '_pending'), 'max-age=0')
    expect(cookie_headers).not_to include("#{name}=")
    expect(rack_mock_session.cookie_jar.to_hash[name]).to eq(value)
    expect(rack_mock_session.cookie_jar.to_hash[name.sub(/_session\z/, '_pending')].to_s).to be_empty

    get 'https://docs.example/api/v1/?resource=secret'
    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('<span class="docs-identity">admin</span>')
    expect(DocumentationOAuthSpec::Config.lookups.last).to eq([1, 'PRIVATE_ACCESS_TOKEN'])
    expect(post_authenticated.last).to eq('admin')
  end

  it 'uses fixed issuer URLs, PKCE and encrypted scoped cookies, then restores a clean destination' do
    authorization = sign_in
    expect(authorization).to include('client_id' => 'docs-client', 'code_challenge_method' => 'S256', 'scope' => 'all')
    expect(transport).to have_received(:post) do |uri, parameters|
      expect(uri.to_s).to eq('https://issuer.example/api/_auth/oauth2/token')
      verifier = parameters.fetch('code_verifier')
      expect(authorization['code_challenge']).to eq(Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false))
      expect(parameters).to include('client_id' => 'docs-client', 'client_secret' => oauth_options[:client_secret])
    end
    expect(last_response.location).to eq('https://docs.example/api/v1/?resource=secret#root-secret-index')
    expect(cookie_headers).to include('secure', 'httponly', 'samesite=lax', 'path=/api/')
    expect(cookie_headers).not_to include('PRIVATE_ACCESS_TOKEN', oauth_options[:client_secret], 'IGNORED_REFRESH', 'domain=')
    get 'https://docs.example/api/v1/?resource=secret'
    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('ROLE_FILTERED_RESOURCE')
    expect(last_response.body).not_to include('PRIVATE_ACCESS_TOKEN', oauth_options[:client_secret], 'IGNORED_REFRESH')
    expect(last_response.headers).to include('Cache-Control' => 'private, no-store', 'Referrer-Policy' => 'strict-origin')
    expect(post_authenticated).to include('admin')
  end

  context 'with a single-version index containing account controls' do
    let(:api_server) { build_api_server(versions: [1]) }

    [false, true].each do |signed_in|
      it "uses strict-origin on documentation GET and HEAD responses when signed #{signed_in ? 'in' : 'out'}" do
        sign_in if signed_in
        %w[/api/ /api/v1/ /api/v1/?resource=secret /api/v1/?page=authentication].each do |path|
          %i[get head].each do |method|
            public_send(method, "https://docs.example#{path}")
            expect(last_response.status).to eq(200)
            expect(last_response.headers).to include('Cache-Control' => 'private, no-store', 'Referrer-Policy' => 'strict-origin')
          end
        end
      end
    end
  end

  it 'keeps no-referrer on login, callback and sign-out redirects and failures' do
    authorization = begin_login
    expect(last_response.headers).to include('Referrer-Policy' => 'no-referrer')
    get 'https://docs.example/api/_documentation/oauth/callback', code: 'one-use-code', state: authorization.fetch('state')
    expect(last_response.status).to eq(303)
    expect(last_response.headers).to include('Referrer-Policy' => 'no-referrer')
    get 'https://docs.example/api/_documentation/oauth/callback', code: 'unsolicited', state: 'x' * 43
    expect(last_response.status).to eq(400)
    expect(last_response.headers).to include('Referrer-Policy' => 'no-referrer')
    get 'https://docs.example/api/_documentation/oauth/login', page: 'arbitrary'
    expect(last_response.status).to eq(400)
    expect(last_response.headers).to include('Referrer-Policy' => 'no-referrer')
    csrf = session_csrf
    post 'https://docs.example/api/_documentation/oauth/logout', { csrf: 'wrong' }, 'HTTP_ORIGIN' => 'https://docs.example'
    expect(last_response.status).to eq(403)
    expect(last_response.headers).to include('Referrer-Policy' => 'no-referrer')
    post 'https://docs.example/api/_documentation/oauth/logout', { csrf: }, 'HTTP_ORIGIN' => 'https://docs.example'
    expect(last_response.status).to eq(303)
    expect(last_response.headers).to include('Cache-Control' => 'private, no-store', 'Referrer-Policy' => 'no-referrer')
  end

  %w[application/x-www-form-urlencoded multipart/form-data].each do |encoding|
    it "accepts same-origin sign-out with session CSRF using #{encoding}" do
      sign_in
      csrf = session_csrf
      if encoding == 'multipart/form-data'
        boundary = 'documentation-logout-boundary'
        body = "--#{boundary}\r\nContent-Disposition: form-data; name=\"csrf\"\r\n\r\n#{csrf}\r\n--#{boundary}--\r\n"
        content_type = "#{encoding}; boundary=#{boundary}"
      else
        body = URI.encode_www_form(csrf:)
        content_type = encoding
      end
      post 'https://docs.example/api/_documentation/oauth/logout', body,
           'HTTP_ORIGIN' => 'https://docs.example', 'CONTENT_TYPE' => content_type
      expect(last_response.status).to eq(303)
      expect(last_response.headers).to include('Cache-Control' => 'private, no-store', 'Referrer-Policy' => 'no-referrer')
      expect(last_response.location).to eq('https://docs.example/api/v1/')
      expect(cookie_headers).to include('_session=', '_pending=', 'max-age=0')
      expect(transport).to have_received(:post).with(have_attributes(path: '/api/_auth/oauth2/revoke'), hash_including('token' => 'PRIVATE_ACCESS_TOKEN'))
    end
  end

  it 'keeps only the protected sign-out form when switching is unavailable' do
    sign_in
    get 'https://docs.example/api/v1/'
    forms = last_response.body.scan(%r{<form method="post" action="https://docs.example/api/_documentation/oauth/logout">(.*?)</form>}m).flatten
    expect(forms.length).to eq(1)
    expect(forms.first).to include('>Sign out</button>')
    expect(forms.first).to match(/name="csrf" value="[\w-]{43}"/)
    expect(forms.first).not_to include('name="switch_user"', '>Switch user</button>')
  end

  context 'with valid session CSRF and a switch-capable client' do
    let(:oauth_options) { super().merge(switch_user: true, switch_user_revoke_params: { 'end_shared_session' => '1' }) }

    it 'places the native switch-user form before sign-out without changing their protected fields' do
      sign_in
      get 'https://docs.example/api/v1/'
      forms = last_response.body.scan(%r{<form method="post" action="https://docs.example/api/_documentation/oauth/logout">(.*?)</form>}m).flatten
      expect(forms.length).to eq(2)
      expect(forms.first).to include('name="switch_user" value="1"', '>Switch user</button>')
      expect(forms.last).to include('>Sign out</button>')
      expect(forms.last).not_to include('name="switch_user"')
      csrf_fields = forms.map { |form| form[/name="csrf" value="([^"]+)"/, 1] }
      expect(csrf_fields.first).to match(/\A[\w-]{43}\z/)
      expect(csrf_fields.last).to eq(csrf_fields.first)
    end

    [nil, 'null', 'https://foreign.example', 'http://docs.example', 'https://docs.example:444'].each do |origin|
      [false, true].each do |switch_user|
        it "rejects #{switch_user ? 'switching' : 'sign-out'} from #{origin || 'an absent Origin'} without sign-out effects" do
          sign_in
          csrf = session_csrf
          cookie = rack_mock_session.cookie_jar.to_hash.find { |name, _| name.end_with?('_session') }
          fields = { csrf: }
          fields[:switch_user] = '1' if switch_user
          expect_switch_refused(cookie, '', URI.encode_www_form(fields), origin:)
          get 'https://docs.example/api/v1/?resource=secret'
          expect(last_response.body).to include('ROLE_FILTERED_RESOURCE', '<span class="docs-identity">admin</span>')
        end
      end
    end

    it 'accepts a native URL-encoded switch with the exact origin and session CSRF' do
      sign_in
      csrf = session_csrf
      post 'https://docs.example/api/_documentation/oauth/logout', URI.encode_www_form(csrf:, switch_user: '1'),
           'HTTP_ORIGIN' => 'https://docs.example', 'CONTENT_TYPE' => 'application/x-www-form-urlencoded'
      expect(last_response.status).to eq(303)
      expect(last_response.headers).to include('Cache-Control' => 'private, no-store', 'Referrer-Policy' => 'no-referrer')
      expect(last_response.location).to eq('https://docs.example/api/_documentation/oauth/login?version=1')
      expect(cookie_headers).to include('_session=', '_pending=', 'max-age=0')
      expect(transport).to have_received(:post).with(have_attributes(path: '/api/_auth/oauth2/revoke'),
                                                     'client_id' => 'docs-client', 'client_secret' => oauth_options[:client_secret],
                                                     'token' => 'PRIVATE_ACCESS_TOKEN', 'token_type_hint' => 'access_token',
                                                     'end_shared_session' => '1')
    end

    it 'carries the current preference only through a protected switch-user restart' do
      sign_in
      csrf = session_csrf
      expect(last_response.body).to include('data-documentation-theme')
      post 'https://docs.example/api/_documentation/oauth/logout', { csrf:, switch_user: '1', theme: 'auto' },
           'HTTP_ORIGIN' => 'https://docs.example'
      expect(last_response.status).to eq(303)
      expect(last_response.location).to eq('https://docs.example/api/_documentation/oauth/login?version=1&theme=auto&theme_return=1')
      get last_response.location
      expect(URI.decode_www_form(URI(last_response.location).query).to_h)
        .to include('theme' => 'auto', 'theme_return' => '1')
    end
  end

  it 'consumes pending state and rejects replay without another token request' do
    authorization = sign_in
    cookie = rack_mock_session.cookie_jar.to_hash.find { |name, _| name.end_with?('_session') }
    get 'https://docs.example/api/_documentation/oauth/callback', code: 'one-use-code', state: authorization.fetch('state')
    expect_existing_session_after_failed_callback(cookie)
    expect(transport).to have_received(:post).once
  end

  context 'with an existing authenticated documentation session' do
    def sign_in_cookie
      sign_in
      rack_mock_session.cookie_jar.to_hash.find { |name, _| name.end_with?('_session') }
    end

    it 'preserves the session after an unsolicited callback without pending state' do
      cookie = sign_in_cookie
      get 'https://docs.example/api/_documentation/oauth/callback'
      expect_existing_session_after_failed_callback(cookie)
      expect(transport).to have_received(:post).once
    end

    { 'missing state' => { code: 'code' },
      'mismatched state' => { code: 'code', state: 'x' * 43 },
      'malformed state' => { code: 'code', 'state[]' => 'bad' } }.each do |failure, query|
      it "preserves the session after #{failure} and consumes pending state" do
        cookie = sign_in_cookie
        begin_login
        get 'https://docs.example/api/_documentation/oauth/callback', query
        expect_existing_session_after_failed_callback(cookie)
        expect(transport).to have_received(:post).once
      end
    end

    it 'preserves the session after cancellation with the expected state' do
      cookie = sign_in_cookie
      authorization = begin_login
      get 'https://docs.example/api/_documentation/oauth/callback', error: 'access_denied', state: authorization.fetch('state')
      expect_existing_session_after_failed_callback(cookie)
      expect(transport).to have_received(:post).once
    end

    it 'preserves the session after a callback with the expected state but no code' do
      cookie = sign_in_cookie
      authorization = begin_login
      get 'https://docs.example/api/_documentation/oauth/callback', state: authorization.fetch('state')
      expect_existing_session_after_failed_callback(cookie)
      expect(transport).to have_received(:post).once
    end

    it 'preserves the session after duplicate callback fields' do
      cookie = sign_in_cookie
      authorization = begin_login
      state = authorization.fetch('state')
      get "https://docs.example/api/_documentation/oauth/callback?code=code&state=#{state}&state=#{state}"
      expect_existing_session_after_failed_callback(cookie)
      expect(transport).to have_received(:post).once
    end

    it 'preserves the session when pending state expires' do
      cookie = sign_in_cookie
      authorization = begin_login
      allow(Time).to receive(:now).and_return(Time.now + 601)
      get 'https://docs.example/api/_documentation/oauth/callback', code: 'code', state: authorization.fetch('state')
      expect_existing_session_after_failed_callback(cookie)
      expect(transport).to have_received(:post).once
    end

    it 'preserves the session when token exchange fails' do
      cookie = sign_in_cookie
      authorization = begin_login
      allow(transport).to receive(:post).and_raise(described_class::Failure, 'PRIVATE_PROVIDER_ERROR')
      get 'https://docs.example/api/_documentation/oauth/callback', code: 'code', state: authorization.fetch('state')
      expect(last_response.body).not_to include('PRIVATE_PROVIDER_ERROR')
      expect_existing_session_after_failed_callback(cookie)
      expect(transport).to have_received(:post).twice
    end

    it 'preserves the session when token exchange returns an invalid reply' do
      cookie = sign_in_cookie
      authorization = begin_login
      allow(transport).to receive(:post).and_return('{invalid JSON')
      get 'https://docs.example/api/_documentation/oauth/callback', code: 'code', state: authorization.fetch('state')
      expect_existing_session_after_failed_callback(cookie)
      expect(transport).to have_received(:post).twice
    end
  end

  [nil, 'tampered'].each do |value|
    it "does not create a session after an unsolicited callback with #{value ? 'an invalid' : 'no'} session cookie" do
      if value
        sign_in
        name = rack_mock_session.cookie_jar.to_hash.keys.find { |key| key.end_with?('_session') }
        set_cookie "#{name}=#{value}; path=/api/", URI('https://docs.example/api/')
      end
      get 'https://docs.example/api/_documentation/oauth/callback', code: 'unsolicited', state: 'x' * 43
      expect(last_response.status).to eq(400)
      get 'https://docs.example/api/v1/?resource=secret'
      expect(last_response.status).to eq(200)
      expect(last_response.body).not_to include('class="docs-identity"', 'name="csrf"')
      expect(DocumentationOAuthSpec::Config.lookups).to be_empty
      expect(transport).to have_received(:post).exactly(value ? 1 : 0).times
    end
  end

  it 'returns to the validated resource directory and its fragment after sign-in' do
    get 'https://docs.example/api/_documentation/oauth/login', version: '1', page: 'resources', fragment: 'resources'
    expect(last_response.status).to eq(302)
    authorization = URI.decode_www_form(URI(last_response.location).query).to_h
    get 'https://docs.example/api/_documentation/oauth/callback', code: 'code', state: authorization.fetch('state')
    expect(last_response.status).to eq(303)
    expect(last_response.location).to eq('https://docs.example/api/v1/?page=resources#resources')
  end

  it 'rejects malformed directory selectors and arbitrary return locations' do
    ['?page[]=resources', '?page=resourcez', '?page=resources&resource=secret',
     '?page=resources&return=https://foreign.example/', '?page=resources&fragment=bad%2Fanchor'].each do |query|
      get "https://docs.example/api/_documentation/oauth/login#{query}"
      expect(last_response.status).to eq(400)
      expect(last_response.body).not_to include('foreign.example')
    end
    expect(transport).not_to have_received(:post)
  end

  it 'rejects a mismatched state, cancellation and duplicate callback inputs without exchanging a code' do
    [{ state: 'x' * 43, code: 'code' }, { error: 'access_denied' }, { 'state[]' => 'bad', code: 'code' }].each do |query|
      begin_login
      get 'https://docs.example/api/_documentation/oauth/callback', query
      expect(last_response.status).to eq(400)
      expect(last_response.body).to include('Try again')
    end
    expect(transport).not_to have_received(:post)
  end

  it 'rejects an expired pending cookie' do
    authorization = begin_login
    allow(Time).to receive(:now).and_return(Time.now + 601)
    get 'https://docs.example/api/_documentation/oauth/callback', code: 'code', state: authorization.fetch('state')
    expect(last_response.status).to eq(400)
    expect(transport).not_to have_received(:post)
  end

  it 'bounds session expiry by its configured lifetime and clears expired sessions' do
    sign_in
    DocumentationOAuthSpec::Config.users[[1, 'api-token']] = DocumentationOAuthSpec::User.new('admin')
    name, value = rack_mock_session.cookie_jar.to_hash.find { |key, _| key.end_with?('_session') }
    allow(Time).to receive(:now).and_return(Time.now + 1801)
    get 'https://docs.example/api/v1/', {}, 'HTTP_COOKIE' => "#{name}=#{Rack::Utils.escape(value)}", 'HTTP_AUTHORIZATION' => 'Bearer api-token'
    expect(last_response.status).to eq(200)
    expect(last_response.body).not_to include('ROLE_FILTERED_RESOURCE')
    expect(cookie_headers).to include('max-age=0')
    expect(DocumentationOAuthSpec::Config.lookups).to be_empty
  end

  it 'clears a tampered cookie and does not make its contents an API credential' do
    sign_in
    name = rack_mock_session.cookie_jar.to_hash.keys.find { |key| key.end_with?('_session') }
    set_cookie "#{name}=tampered; path=/api/", URI('https://docs.example/api/')
    get 'https://docs.example/api/v1/'
    expect(last_response.status).to eq(200)
    expect(DocumentationOAuthSpec::Config.lookups).to be_empty
    expect(cookie_headers).to include('max-age=0')
  end

  it 'revalidates the user role and token through the requested version' do
    sign_in
    get 'https://docs.example/api/v2/?resource=secret'
    expect(last_response.status).to eq(404)
    expect(DocumentationOAuthSpec::Config.lookups).to include([2, 'PRIVATE_ACCESS_TOKEN'])
    DocumentationOAuthSpec::Config.users[[1, 'PRIVATE_ACCESS_TOKEN']] = DocumentationOAuthSpec::User.new('member')
    sign_in
    get 'https://docs.example/api/v1/?resource=secret'
    expect(last_response.status).to eq(404)
  end

  it 'ignores the docs cookie for OPTIONS and API GET and POST actions' do
    sign_in
    options 'https://docs.example/api/v1/'
    expect(DocumentationOAuthSpec::Config.lookups).to be_empty
    get "https://docs.example#{secret_action_path(:index)}"
    expect(last_response.status).to eq(401)
    post "https://docs.example#{secret_action_path(:create)}", {}, 'CONTENT_TYPE' => 'application/json'
    expect(last_response.status).to eq(401)
    expect(DocumentationOAuthSpec::Config.lookups).to be_empty
  end

  it 'uses only the cookie token despite explicit Authorization, custom and query credentials' do
    sign_in
    DocumentationOAuthSpec::Config.users[[1, 'explicit']] = DocumentationOAuthSpec::User.new('member')
    [{ 'HTTP_AUTHORIZATION' => 'Bearer explicit' }, { 'HTTP_AUTHORIZATION' => 'broken' },
     { 'HTTP_X_HAVEAPI_OAUTH2_TOKEN' => 'explicit' }].each do |env|
      DocumentationOAuthSpec::Config.lookups.clear
      post_authenticated.clear
      get 'https://docs.example/api/v1/', {}, env
      expect(last_response.status).to eq(200)
      expect(DocumentationOAuthSpec::Config.lookups).to eq([[1, 'PRIVATE_ACCESS_TOKEN']])
      expect(post_authenticated).to eq(['admin'])
      expect(last_response.body).to include('class="docs-identity">admin</span>')
      expect(DocumentationOAuthSpec::Config.requests.last).to include(
        authorization: env['HTTP_AUTHORIZATION'], custom: env['HTTP_X_HAVEAPI_OAUTH2_TOKEN']
      )
    end
    DocumentationOAuthSpec::Config.lookups.clear
    get 'https://docs.example/api/v1/?access_token=explicit'
    expect(DocumentationOAuthSpec::Config.lookups).to eq([[1, 'PRIVATE_ACCESS_TOKEN']])
    expect(DocumentationOAuthSpec::Config.requests.last).to include(query: 'access_token=explicit', parameters: hash_including('access_token' => 'explicit'))
  end

  it 'ignores the cookie on another origin and on plain HTTP' do
    sign_in
    name, value = rack_mock_session.cookie_jar.to_hash.find { |key, _| key.end_with?('_session') }
    cookie = "#{name}=#{Rack::Utils.escape(value)}"
    get 'http://docs.example/api/v1/', {}, 'HTTP_COOKIE' => cookie
    get 'https://foreign.example/api/v1/', {}, 'HTTP_COOKIE' => cookie
    expect(DocumentationOAuthSpec::Config.lookups).to be_empty
  end

  it 'ignores explicit token conflicts and metadata-declared API credentials for documentation identity' do
    sign_in
    get 'https://docs.example/api/v1/', {}, 'HTTP_AUTHORIZATION' => 'Bearer one', 'HTTP_X_HAVEAPI_OAUTH2_TOKEN' => 'two'
    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('class="docs-identity">admin</span>')
    expect(DocumentationOAuthSpec::Config.requests.last).to include(authorization: 'Bearer one', custom: 'two')
    metadata = api_server.auth_chain.provider_descriptions(1)
    allow(api_server.auth_chain).to receive(:provider_descriptions).and_return(metadata.merge(
                                                                                 token: { http_header: 'X-Alternate-Token', query_parameter: :_alternate }
                                                                               ))
    get 'https://docs.example/api/v1/', {}, 'HTTP_X_ALTERNATE_TOKEN' => ''
    get 'https://docs.example/api/v1/?_alternate='
    expect(DocumentationOAuthSpec::Config.lookups).to eq(Array.new(3) { [1, 'PRIVATE_ACCESS_TOKEN'] })
  end

  it 'keeps documentation anonymous without a valid cookie despite API credentials' do
    DocumentationOAuthSpec::Config.users[[1, 'api-token']] = DocumentationOAuthSpec::User.new('admin')
    headers = { 'HTTP_AUTHORIZATION' => 'Bearer api-token', 'HTTP_X_HAVEAPI_OAUTH2_TOKEN' => 'another-token' }
    [nil, 'tampered'].each do |cookie|
      env = headers.dup
      env['HTTP_COOKIE'] = "haveapi_docs_#{Digest::SHA256.hexdigest('/api/')[0, 12]}_session=#{cookie}" if cookie
      get 'https://docs.example/api/v1/?access_token=query-token', {}, env
      expect(last_response.status).to eq(200)
      expect(last_response.headers['www-authenticate']).to be_nil
      expect(last_response.body).not_to include('class="docs-identity"', 'name="csrf"')
      expect(DocumentationOAuthSpec::Config.lookups).to be_empty
    end
  end

  it 'validates documentation HEAD through the cookie token without API credential fallback' do
    sign_in
    post_authenticated.clear
    head 'https://docs.example/api/v1/', {}, 'HTTP_AUTHORIZATION' => 'Bearer other'
    expect(last_response.status).to eq(200)
    expect(last_response.body).to eq('')
    expect(DocumentationOAuthSpec::Config.lookups).to eq([[1, 'PRIVATE_ACCESS_TOKEN']])
    expect(post_authenticated).to eq(['admin'])
    expect(DocumentationOAuthSpec::Config.requests.last[:authorization]).to eq('Bearer other')
  end

  it 'resolves multiversion index identity independently for each version without the API chain' do
    sign_in
    DocumentationOAuthSpec::Config.users[[2, 'PRIVATE_ACCESS_TOKEN']] = DocumentationOAuthSpec::User.new('member')
    allow(api_server.auth_chain).to receive(:authenticate).and_call_original
    allow(api_server).to receive(:describe).and_call_original
    post_authenticated.clear
    get 'https://docs.example/api/', {}, 'HTTP_AUTHORIZATION' => 'Bearer api-token'
    expect(last_response.status).to eq(200)
    expect(DocumentationOAuthSpec::Config.lookups).to eq([[1, 'PRIVATE_ACCESS_TOKEN'], [2, 'PRIVATE_ACCESS_TOKEN']])
    expect(post_authenticated).to eq(%w[admin member])
    expect(api_server).to have_received(:describe).once
    expect(api_server.auth_chain).not_to have_received(:authenticate)
    expect(last_response.body).not_to include('class="docs-identity"', 'name="csrf"')
  end

  it 'still uses explicit API credentials for OPTIONS without authenticating through the docs cookie' do
    sign_in
    DocumentationOAuthSpec::Config.users[[1, 'api-token']] = DocumentationOAuthSpec::User.new('member')
    options 'https://docs.example/api/v1/', {}, 'HTTP_AUTHORIZATION' => 'Bearer api-token'
    expect(last_response.status).to eq(200)
    expect(DocumentationOAuthSpec::Config.lookups).to eq([[1, 'api-token']])
    expect(last_response.body).not_to include('ROLE_FILTERED_RESOURCE')
  end

  it 'revalidates the cookie on keyed and conditional search requests and rejects a changed permission key' do
    sign_in
    get 'https://docs.example/api/v1/'
    key = last_response.body[/data-search-view-key="([a-f0-9]{64})"/, 1]
    expect(key).not_to be_nil
    url = "https://docs.example/api/v1/?page=resources&search_index=#{key}"
    DocumentationOAuthSpec::Config.lookups.clear
    get url, {}, 'HTTP_AUTHORIZATION' => 'Bearer one', 'HTTP_X_HAVEAPI_OAUTH2_TOKEN' => 'two'
    expect(last_response.status).to eq(200)
    expect(last_response.headers['cache-control']).to eq('private, max-age=86400, immutable')
    get url, {}, 'HTTP_IF_NONE_MATCH' => %("#{key}")
    expect(last_response.status).to eq(304)
    expect(DocumentationOAuthSpec::Config.lookups).to eq(Array.new(2) { [1, 'PRIVATE_ACCESS_TOKEN'] })
    DocumentationOAuthSpec::Config.users[[1, 'PRIVATE_ACCESS_TOKEN']] = DocumentationOAuthSpec::User.new('member')
    get url
    expect(last_response.status).to eq(409)
    expect(last_response.body).not_to include('data-documentation-search-index')
    expect(DocumentationOAuthSpec::Config.lookups).to eq(Array.new(3) { [1, 'PRIVATE_ACCESS_TOKEN'] })
  end

  it 'does not privately cache a matching anonymous index while clearing an invalid cookie' do
    get 'https://docs.example/api/v1/'
    key = last_response.body[/data-search-view-key="([a-f0-9]{64})"/, 1]
    expect(key).not_to be_nil
    name = "haveapi_docs_#{Digest::SHA256.hexdigest('/api/')[0, 12]}_session"
    get "https://docs.example/api/v1/?page=resources&search_index=#{key}", {}, 'HTTP_COOKIE' => "#{name}=tampered"
    expect(last_response.status).to eq(200)
    expect(last_response.headers['cache-control']).to eq('private, no-store')
    expect(last_response.headers['etag']).to be_nil
    expect(cookie_headers).to include("#{name}=", 'max-age=0')
    expect(DocumentationOAuthSpec::Config.lookups).to be_empty
  end

  it 'clears a revoked cookie and remains anonymous instead of trying a valid API token' do
    sign_in
    DocumentationOAuthSpec::Config.users.delete([1, 'PRIVATE_ACCESS_TOKEN'])
    DocumentationOAuthSpec::Config.users[[1, 'api-token']] = DocumentationOAuthSpec::User.new('admin')
    get 'https://docs.example/api/v1/', {}, 'HTTP_AUTHORIZATION' => 'Bearer api-token'
    expect(last_response.status).to eq(200)
    expect(last_response.headers['www-authenticate']).to be_nil
    expect(last_response.body).not_to include('class="docs-identity"', 'name="csrf"')
    expect(DocumentationOAuthSpec::Config.lookups).to eq([[1, 'PRIVATE_ACCESS_TOKEN']])
    expect(cookie_headers).to include('max-age=0')
  end

  it 'binds encrypted sessions to the configured client even with the same server secret and mount' do
    sign_in
    name, value = rack_mock_session.cookie_jar.to_hash.find { |key, _| key.end_with?('_session') }
    other = HaveAPI::Server.new(self.class::ApiModule)
    other.use_version(1)
    other.auth_chain << DocumentationOAuthSpec::Provider
    other.documentation_oauth(**oauth_options, client_id: 'different-client')
    other.mount('/api/')
    response = Rack::MockRequest.new(other.app).get('https://docs.example/api/v1/',
                                                    'HTTP_HOST' => 'docs.example',
                                                    'HTTP_COOKIE' => "#{name}=#{Rack::Utils.escape(value)}")
    expect(response.status).to eq(200)
    expect(response.body).not_to include('ROLE_FILTERED_RESOURCE')
    expect(DocumentationOAuthSpec::Config.lookups).to be_empty
  end

  it 'requires same-origin and session CSRF before revocation' do
    sign_in
    post 'https://docs.example/api/_documentation/oauth/logout', csrf: 'wrong'
    expect(last_response.status).to eq(403)
    get 'https://docs.example/api/v1/'
    csrf = last_response.body[/name="csrf" value="([^"]+)"/, 1]
    expect(csrf).not_to be_nil
    post 'https://docs.example/api/_documentation/oauth/logout', { csrf: }, 'HTTP_ORIGIN' => 'https://foreign.example'
    expect(last_response.status).to eq(403)
    expect(transport).to have_received(:post).once
    get 'https://docs.example/api/v1/?resource=secret'
    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('ROLE_FILTERED_RESOURCE')
    post 'https://docs.example/api/_documentation/oauth/logout', { csrf: }, 'HTTP_ORIGIN' => 'https://docs.example'
    expect(last_response.status).to eq(303)
    expect(transport).to have_received(:post).with(have_attributes(path: '/api/_auth/oauth2/revoke'), hash_including('token' => 'PRIVATE_ACCESS_TOKEN'))
    expect(cookie_headers).to include('max-age=0')
    DocumentationOAuthSpec::Config.lookups.clear
    get 'https://docs.example/api/v1/?resource=secret'
    expect(last_response.status).to eq(200)
    expect(last_response.body).not_to include('class="docs-identity"', 'name="csrf"')
    expect(DocumentationOAuthSpec::Config.lookups).to be_empty
  end

  it 'clears local cookies and reports the revoke failure without leaking details' do
    sign_in
    get 'https://docs.example/api/v1/'
    csrf = last_response.body[/name="csrf" value="([^"]+)"/, 1]
    allow(transport).to receive(:post).and_raise(described_class::Failure, 'PRIVATE_PROVIDER_ERROR')
    post 'https://docs.example/api/_documentation/oauth/logout', { csrf: }, 'HTTP_ORIGIN' => 'https://docs.example'
    expect(last_response.status).to eq(502)
    expect(last_response.headers).to include('Cache-Control' => 'private, no-store', 'Referrer-Policy' => 'no-referrer')
    expect(last_response.body).to include('Local sign-out succeeded', 'may remain until it expires')
    expect(last_response.body).not_to include('PRIVATE_PROVIDER_ERROR', 'PRIVATE_ACCESS_TOKEN')
    expect(cookie_headers).to include('max-age=0')
  end

  it 'disables user switching by default even for an authenticated documentation cookie' do
    sign_in
    controls = capture_controls
    csrf = session_csrf
    expect(controls.last).to include(signed_in: true)
    expect(controls.last).not_to have_key(:switch_user)
    cookie = rack_mock_session.cookie_jar.to_hash.find { |name, _| name.end_with?('_session') }
    expect_switch_refused(cookie, '', URI.encode_www_form(csrf:, switch_user: '1'))
  end

  it 'requires a strict Boolean switch-user capability' do
    [nil, 0, 1, 'true', 'false', [], {}].each do |value|
      expect { described_class.new(**oauth_options, switch_user: value) }.to raise_error(described_class::Invalid)
    end
    expect { described_class.new(**oauth_options, switch_user: false) }.not_to raise_error
  end

  it 'requires static string keys and values for switch-user revoke parameters' do
    [nil, [], 'PRIVATE_VALUE', { end_shared_session: 'PRIVATE_VALUE' }, { 'extra' => nil },
     { 'extra' => true }, { 'extra' => 1 }, { 'extra' => [] }, { 'extra' => { 'nested' => 'PRIVATE_VALUE' } }].each do |value|
      expect { described_class.new(**oauth_options, switch_user_revoke_params: value) }
        .to raise_error(described_class::Invalid, 'Invalid documentation OAuth switch-user revoke parameters')
    end
  end

  %w[client_id client_secret token token_type_hint].each do |field|
    it "rejects overriding required revoke field #{field} in configuration" do
      expect { described_class.new(**oauth_options, switch_user_revoke_params: { field => 'PRIVATE_VALUE' }) }
        .to raise_error(described_class::Invalid, 'Invalid documentation OAuth switch-user revoke parameters')
    end
  end

  it 'keeps configured switch-user revoke parameters inert when switching is disabled' do
    oauth_options[:switch_user_revoke_params] = { 'end_shared_session' => '1' }
    sign_in
    controls = capture_controls
    csrf = session_csrf
    expect(controls.last).not_to have_key(:switch_user)
    cookie = rack_mock_session.cookie_jar.to_hash.find { |name, _| name.end_with?('_session') }
    expect_switch_refused(cookie, '', URI.encode_www_form(csrf:, switch_user: '1'))
    post 'https://docs.example/api/_documentation/oauth/logout', { csrf: }, 'HTTP_ORIGIN' => 'https://docs.example'
    expect(last_response.status).to eq(303)
    expect(transport).to have_received(:post).with(have_attributes(path: '/api/_auth/oauth2/revoke'),
                                                   'client_id' => 'docs-client', 'client_secret' => oauth_options[:client_secret],
                                                   'token' => 'PRIVATE_ACCESS_TOKEN', 'token_type_hint' => 'access_token')
  end

  [false, true].each do |configured|
    context "with shared SSO and #{configured ? 'configured' : 'default'} switch-user revoke parameters" do
      let(:oauth_options) do
        super().merge(switch_user: true).tap do |options|
          options[:switch_user_revoke_params] = { 'end_shared_session' => '1' } if configured
        end
      end

      it 'revokes only the documentation token and lets the provider decide whether fresh authorization reuses SSO' do
        provider = DocumentationOAuthSpec::SharedSSOProvider.new
        allow(transport).to receive(:post).with(have_attributes(path: '/api/_auth/oauth2/revoke'), anything) do |_, parameters|
          provider.revoke(parameters)
        end
        sign_in
        csrf = session_csrf
        post 'https://docs.example/api/_documentation/oauth/logout', { csrf:, switch_user: '1' }, 'HTTP_ORIGIN' => 'https://docs.example'
        expect(last_response.status).to eq(303)
        fields = { 'client_id' => 'docs-client', 'client_secret' => oauth_options[:client_secret],
                   'token' => 'PRIVATE_ACCESS_TOKEN', 'token_type_hint' => 'access_token' }
        fields['end_shared_session'] = '1' if configured
        expect(transport).to have_received(:post).with(have_attributes(path: '/api/_auth/oauth2/revoke'), fields)
        expect(provider.valid_token?('PRIVATE_ACCESS_TOKEN')).to be(false)
        expect(provider.valid_token?('OTHER_ACCESS_TOKEN')).to be(true)
        get last_response.location
        expect(last_response.status).to eq(302)
        expect(provider.fresh_authorization_identity).to eq(configured ? nil : 'admin')
      end
    end
  end

  context 'with user switching enabled' do
    let(:oauth_options) { super().merge(switch_user: true, switch_user_revoke_params: { 'end_shared_session' => '1' }) }

    it 'requires an authenticated documentation session before switching' do
      post 'https://docs.example/api/_documentation/oauth/logout', { csrf: 'x' * 43, switch_user: '1' },
           'HTTP_ORIGIN' => 'https://docs.example'
      expect(last_response.status).to eq(403)
      expect(cookie_headers).to be_empty
      expect(transport).not_to have_received(:post)
    end

    it 'requires the configured HTTPS origin before switching' do
      sign_in
      csrf = session_csrf
      name, value = rack_mock_session.cookie_jar.to_hash.find { |key, _| key.end_with?('_session') }
      %w[http://docs.example https://foreign.example].each do |origin|
        post "#{origin}/api/_documentation/oauth/logout", { csrf:, switch_user: '1' },
             'HTTP_ORIGIN' => 'https://docs.example', 'HTTP_COOKIE' => "#{name}=#{Rack::Utils.escape(value)}"
        expect(last_response.status).to eq(400)
        expect(cookie_headers).to be_empty
      end
      expect(transport).to have_received(:post).once
    end

    it 'copies configured revoke fields before the caller mutates its hash, keys or values' do
      key = +'end_shared_session'
      value = +'1'
      parameters = {}.compare_by_identity
      parameters[key] = value
      oauth_options[:switch_user_revoke_params] = parameters
      app
      key.replace('changed')
      value.replace('changed')
      parameters.clear
      parameters['token'] = 'BROWSER_TOKEN'
      sign_in
      csrf = session_csrf
      post 'https://docs.example/api/_documentation/oauth/logout', { csrf:, switch_user: '1' }, 'HTTP_ORIGIN' => 'https://docs.example'
      expect(last_response.status).to eq(303)
      expect(transport).to have_received(:post).with(have_attributes(path: '/api/_auth/oauth2/revoke'),
                                                     'client_id' => 'docs-client', 'client_secret' => oauth_options[:client_secret],
                                                     'token' => 'PRIVATE_ACCESS_TOKEN', 'token_type_hint' => 'access_token',
                                                     'end_shared_session' => '1')
    end

    it 'sends the original revoke form on ordinary sign-out even if the browser supplies extra fields' do
      sign_in
      csrf = session_csrf
      post 'https://docs.example/api/_documentation/oauth/logout', { csrf:, end_shared_session: '1', token: 'BROWSER_TOKEN' },
           'HTTP_ORIGIN' => 'https://docs.example'
      expect(last_response.status).to eq(303)
      expect(last_response.location).to eq('https://docs.example/api/v1/')
      expect(transport).to have_received(:post).with(have_attributes(path: '/api/_auth/oauth2/revoke'),
                                                     'client_id' => 'docs-client', 'client_secret' => oauth_options[:client_secret],
                                                     'token' => 'PRIVATE_ACCESS_TOKEN', 'token_type_hint' => 'access_token')
    end

    it 'offers switching only after validated documentation-cookie authentication' do
      controls = capture_controls
      get 'https://docs.example/api/v1/'
      expect(controls.last).to include(signed_in: false, csrf_token: nil)
      expect(controls.last).not_to have_key(:switch_user)
      sign_in
      get 'https://docs.example/api/v1/'
      expect(controls.last).to include(signed_in: true, switch_user: true)
      name = rack_mock_session.cookie_jar.to_hash.keys.find { |key| key.end_with?('_session') }
      set_cookie "#{name}=tampered; path=/api/", URI('https://docs.example/api/')
      get 'https://docs.example/api/v1/'
      expect(controls.last).to include(signed_in: false, csrf_token: nil)
      expect(controls.last).not_to have_key(:switch_user)
    end

    it 'revokes and clears the old session before starting fresh state and PKCE at the fixed login' do
      original = sign_in
      expect(original).not_to have_key('end_shared_session')
      expect(transport).to have_received(:post).with(have_attributes(path: '/api/_auth/oauth2/token'),
                                                     hash_excluding('end_shared_session'))
      csrf = session_csrf
      post 'https://docs.example/api/_documentation/oauth/logout',
           { csrf:, switch_user: '1', version: '2', return: 'https://foreign.example/', scope: 'other',
             client_id: 'BROWSER_CLIENT', client_secret: 'BROWSER_SECRET', token: 'BROWSER_TOKEN',
             token_type_hint: 'refresh_token', end_shared_session: '0', unexpected: 'BROWSER_EXTRA' },
           'HTTP_ORIGIN' => 'https://docs.example'
      expect(last_response.status).to eq(303)
      expect(last_response.location).to eq('https://docs.example/api/_documentation/oauth/login?version=1')
      expect(cookie_headers).to include('_session=', '_pending=', 'max-age=0')
      expect(transport).to have_received(:post).with(have_attributes(path: '/api/_auth/oauth2/revoke'),
                                                     'client_id' => 'docs-client', 'client_secret' => oauth_options[:client_secret],
                                                     'token' => 'PRIVATE_ACCESS_TOKEN', 'token_type_hint' => 'access_token',
                                                     'end_shared_session' => '1')
      get last_response.location
      expect(last_response.status).to eq(302)
      fresh = URI.decode_www_form(URI(last_response.location).query).to_h
      expect(fresh).to include('scope' => 'all', 'code_challenge_method' => 'S256')
      expect(fresh['state']).not_to eq(original['state'])
      expect(fresh['code_challenge']).not_to eq(original['code_challenge'])
      expect(fresh.keys & %w[prompt select_account end_shared_session]).to be_empty
      get 'https://docs.example/api/_documentation/oauth/callback', error: 'access_denied', state: fresh.fetch('state')
      expect(last_response.status).to eq(400)
      DocumentationOAuthSpec::Config.lookups.clear
      get 'https://docs.example/api/v1/'
      expect(last_response.body).not_to include('class="docs-identity"', 'name="csrf"')
      expect(DocumentationOAuthSpec::Config.lookups).to be_empty
      expect(transport).to have_received(:post).twice
    end

    [['', 'switch_user=0'], ['', 'switch_user='], ['', 'switch_user=true'],
     ['', 'switch_user=1&switch_user=1'], ['', 'switch_user[]=1'],
     ['', 'switch_user[mode]=1'], ['?switch_user=1', 'switch_user=1'],
     ['?switch_user=1&switch_user=1', '']].each do |query, fields|
      it "rejects malformed or repeated switch fields #{query} #{fields} before any sign-out effect" do
        sign_in
        csrf = session_csrf
        cookie = rack_mock_session.cookie_jar.to_hash.find { |name, _| name.end_with?('_session') }
        expect_switch_refused(cookie, query, "#{URI.encode_www_form(csrf:)}&#{fields}")
      end
    end

    it 'rejects multipart switching without extending the normal logout parser' do
      sign_in
      csrf = session_csrf
      cookie = rack_mock_session.cookie_jar.to_hash.find { |name, _| name.end_with?('_session') }
      boundary = 'documentation-switch-boundary'
      body = { csrf:, switch_user: '1' }.map do |name, value|
        "--#{boundary}\r\nContent-Disposition: form-data; name=\"#{name}\"\r\n\r\n#{value}\r\n"
      end.join + "--#{boundary}--\r\n"
      expect_switch_refused(cookie, '', body, headers: { 'CONTENT_TYPE' => "multipart/form-data; boundary=#{boundary}" })
    end

    it 'requires the session CSRF and same origin before switching' do
      sign_in
      csrf = session_csrf
      cookie = rack_mock_session.cookie_jar.to_hash.find { |name, _| name.end_with?('_session') }
      expect_switch_refused(cookie, '', URI.encode_www_form(switch_user: '1'))
      expect_switch_refused(cookie, '', URI.encode_www_form(csrf: 'x' * 43, switch_user: '1'))
      expect_switch_refused(cookie, '', URI.encode_www_form(csrf:, switch_user: '1'), origin: 'https://foreign.example')
    end

    it 'keeps truthful local sign-out failure and does not redirect to fresh login when revocation fails' do
      sign_in
      csrf = session_csrf
      allow(transport).to receive(:post).and_raise(described_class::Failure, 'PRIVATE_REVOKE_ERROR')
      post 'https://docs.example/api/_documentation/oauth/logout', { csrf:, switch_user: '1' }, 'HTTP_ORIGIN' => 'https://docs.example'
      expect(last_response.status).to eq(502)
      expect(last_response.headers).to include('Cache-Control' => 'private, no-store', 'Referrer-Policy' => 'no-referrer')
      expect(last_response.headers['location']).to be_nil
      expect(last_response.body).to include('Local sign-out succeeded', 'may remain until it expires')
      expect(last_response.body).not_to include('PRIVATE_REVOKE_ERROR')
      expect(cookie_headers).to include('_session=', '_pending=', 'max-age=0')
      DocumentationOAuthSpec::Config.lookups.clear
      get 'https://docs.example/api/v1/'
      expect(last_response.body).not_to include('class="docs-identity"', 'name="csrf"')
      expect(DocumentationOAuthSpec::Config.lookups).to be_empty
      expect(transport).to have_received(:post).twice
    end

    context 'with one version and an ordinary Basic provider alongside OAuth' do
      let(:api_server) { build_api_server(versions: [1], basic: true) }

      it 'presents the validated cookie identity and switch capability on the single-version index' do
        sign_in
        controls = capture_controls
        get 'https://docs.example/api/'
        expect(last_response.status).to eq(200)
        expect(last_response.body).to include('data-documentation-menu', 'admin', 'name="switch_user" value="1"')
        expect(controls.last).to include(signed_in: true, switch_user: true)
        expect(DocumentationOAuthSpec::Config.lookups.last).to eq([1, 'PRIVATE_ACCESS_TOKEN'])
      end

      it 'uses cookie B identity, filtering and controls while Basic A remains an ordinary API credential' do
        sign_in
        csrf = session_csrf
        cookie = rack_mock_session.cookie_jar.to_hash.find { |name, _| name.end_with?('_session') }
        controls = capture_controls
        authorization = "Basic #{Base64.strict_encode64('basic-reader:basic-password')}"
        DocumentationOAuthSpec::Config.lookups.clear
        get 'https://docs.example/api/', {}, 'HTTP_AUTHORIZATION' => authorization
        expect(last_response.status).to eq(200)
        expect(last_response.body).to include('data-documentation-menu', 'class="docs-identity">admin</span>', 'name="switch_user"')
        expect(last_response.body).not_to include('class="docs-identity">basic-reader</span>')
        expect(controls.last).to include(signed_in: true, switch_user: true)
        get 'https://docs.example/api/v1/?resource=secret', {}, 'HTTP_AUTHORIZATION' => authorization
        expect(last_response.status).to eq(200)
        expect(DocumentationOAuthSpec::Config.lookups).to eq([[1, 'PRIVATE_ACCESS_TOKEN'], [1, 'PRIVATE_ACCESS_TOKEN']])
        expect(post_authenticated.last).to eq('admin')
        DocumentationOAuthSpec::Config.lookups.clear
        get "https://docs.example#{secret_action_path(:index)}", {}, 'HTTP_AUTHORIZATION' => authorization
        expect(last_response.status).to eq(403)
        expect(post_authenticated.last).to eq('basic-reader')
        expect(DocumentationOAuthSpec::Config.lookups).to be_empty
        post 'https://docs.example/api/_documentation/oauth/logout', { csrf:, switch_user: '1' },
             'HTTP_ORIGIN' => 'https://docs.example', 'HTTP_AUTHORIZATION' => authorization
        expect(last_response.status).to eq(303)
        expect(last_response.location).to eq('https://docs.example/api/_documentation/oauth/login?version=1')
        expect(rack_mock_session.cookie_jar.to_hash[cookie.first].to_s).to be_empty
      end

      it 'keeps cookie B identity for malformed or conflicting API credentials' do
        sign_in
        controls = capture_controls
        [{ 'HTTP_AUTHORIZATION' => 'broken' },
         { 'HTTP_AUTHORIZATION' => 'Bearer one', 'HTTP_X_HAVEAPI_OAUTH2_TOKEN' => 'two' }].each do |headers|
          DocumentationOAuthSpec::Config.lookups.clear
          get 'https://docs.example/api/v1/', {}, headers
          expect(last_response.status).to eq(200)
          expect(last_response.body).to include('class="docs-identity">admin</span>', 'name="switch_user"', 'name="csrf"')
          expect(DocumentationOAuthSpec::Config.lookups).to eq([[1, 'PRIVATE_ACCESS_TOKEN']])
          expect(controls.last).to include(signed_in: true, switch_user: true)
        end
      end

      it 'keeps absent or tampered documentation sessions anonymous despite valid Basic A' do
        authorization = "Basic #{Base64.strict_encode64('basic-reader:basic-password')}"
        allow(api_server.auth_chain).to receive(:authenticate).and_call_original
        get 'https://docs.example/api/', {}, 'HTTP_AUTHORIZATION' => authorization
        expect(last_response.status).to eq(200)
        expect(last_response.body).not_to include('class="docs-identity"', 'name="csrf"', 'name="switch_user"')
        sign_in
        name = rack_mock_session.cookie_jar.to_hash.keys.find { |key| key.end_with?('_session') }
        set_cookie "#{name}=tampered; path=/api/", URI('https://docs.example/api/')
        get 'https://docs.example/api/', {}, 'HTTP_AUTHORIZATION' => authorization
        expect(last_response.status).to eq(200)
        expect(last_response.headers['www-authenticate']).to be_nil
        expect(last_response.body).not_to include('class="docs-identity"', 'name="csrf"', 'name="switch_user"')
        expect(api_server.auth_chain).not_to have_received(:authenticate)
        expect(DocumentationOAuthSpec::Config.lookups).to be_empty
      end

      it 'signs out the documentation cookie with cached Basic present and does not revoke Basic identity' do
        sign_in
        csrf = session_csrf
        authorization = "Basic #{Base64.strict_encode64('basic-reader:basic-password')}"
        post 'https://docs.example/api/_documentation/oauth/logout', { csrf: },
             'HTTP_ORIGIN' => 'https://docs.example', 'HTTP_AUTHORIZATION' => authorization
        expect(last_response.status).to eq(303)
        expect(last_response.location).to eq('https://docs.example/api/v1/')
        get 'https://docs.example/api/', {}, 'HTTP_AUTHORIZATION' => authorization
        expect(last_response.body).not_to include('class="docs-identity"', 'name="csrf"')
        get "https://docs.example#{secret_action_path(:index)}", {}, 'HTTP_AUTHORIZATION' => authorization
        expect(last_response.status).to eq(403)
        expect(post_authenticated.last).to eq('basic-reader')
      end
    end
  end

  [{}, { access_token: 'token', token_type: 'Bearer', expires_in: 0 },
   { access_token: 'token', token_type: 'Bearer', expires_in: 'Infinity' },
   { access_token: 'x' * 4096, token_type: 'Bearer', expires_in: 60 }].each do |response|
    it "rejects invalid token reply shape #{response.keys.join('/')} without issuing an authenticated cookie" do
      allow(transport).to receive(:post).and_return(JSON.generate(response))
      authorization = begin_login
      get 'https://docs.example/api/_documentation/oauth/callback', code: 'code', state: authorization.fetch('state')
      expect(last_response.status).to eq(400)
      expect(cookie_headers).to include('max-age=0')
      expect(last_response.body).not_to include('CLIENT_SECRET_NOT_FOR_HTML')
    end
  end

  it 'rejects arbitrary return URLs, arrays and credential-like query keys' do
    ['?return=https://foreign.example/', '?version[]=1', '?version=1&version=2', '?access_token=secret', '?fragment=bad%2Fanchor'].each do |query|
      get "https://docs.example/api/_documentation/oauth/login#{query}"
      expect(last_response.status).to eq(400)
      expect(last_response.body).not_to include('foreign.example', 'secret')
    end
  end

  it 'rejects repeated configuration and configuration after mount without inspecting secrets' do
    app
    expect { api_server.documentation_oauth(**oauth_options) }.to raise_error(ArgumentError)
    expect(api_server.documentation_oauth.inspect).not_to include(oauth_options[:client_secret], oauth_options[:session_secret])
    unconfigured = HaveAPI::Server.new(self.class::ApiModule)
    unconfigured.use_version(1)
    unconfigured.mount('/api/')
    expect { unconfigured.documentation_oauth(**oauth_options) }.to raise_error(ArgumentError, /before mount/)
  end

  it 'rejects insecure config, missing secrets, unknown keys and invalid lifetimes/scopes' do
    [{ redirect_uri: 'http://docs.example/api/_documentation/oauth/callback' }, { session_secret: 'short' },
     { client_secret: [] }, { unknown: 'PRIVATE' }, { session_lifetime: 0 }, { session_lifetime: 86_401 },
     { scope: ['all wrong'] }].each do |changes|
      expect { described_class.new(**oauth_options, **changes) }.to raise_error(described_class::Invalid)
    end
  end

  it 'requires a matching mounted callback and OAuth provider metadata' do
    api = HaveAPI::Server.new(self.class::ApiModule)
    api.use_version([1, 2])
    api.default_version = 1
    api.documentation_oauth(**oauth_options)
    expect { api.mount('/different/') }.to raise_error(described_class::Invalid)
    second = HaveAPI::Server.new(self.class::ApiModule)
    second.use_version(1)
    second.documentation_oauth(**oauth_options)
    expect { second.mount('/api/') }.to raise_error(described_class::Invalid)
  end

  it 'reads only requested-version provider metadata without describing resources' do
    app
    allow(api_server).to receive(:describe_version).and_call_original
    expect(api_server.auth_chain.provider_descriptions(1)).to include(:oauth2)
    expect(api_server.auth_chain.provider_descriptions('absent')).to eq({})
    expect(api_server).not_to have_received(:describe_version)
  end
end
