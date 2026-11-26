require 'haveapi/authentication/base'
require 'rack/oauth2'

module HaveAPI::Authentication
  module OAuth2
    # Abstract class describing the client and what methods it must respond to
    class Client
      # @return [String]
      attr_reader :client_id

      # @return [String]
      attr_reader :redirect_uri

      # @param client_secret [String]
      # @return [Boolean]
      def check_secret(client_secret)
        raise NotImplementedError
      end
    end

    # Abstract class describing the authentication result and what methods it must respond to
    class AuthResult
      # True of the user was authenticated
      # @return [Boolean]
      attr_reader :authenticated

      # True if the authentication process is complete, false if other steps are needed
      # @return [Boolean]
      attr_reader :complete

      # True if the user asked to cancel the authorization process
      # @return [Boolean]
      attr_reader :cancel
    end

    # Abstract class describing ongoing authorization and what methods it must respond to
    class Authorization
      # @return [String, nil]
      attr_reader :code_challenge

      # @return [String, nil]
      attr_reader :code_challenge_method

      # @return [String]
      attr_reader :redirect_uri

      # @param redirect_uri [String]
      # @return [Boolean]
      def check_code_validity(redirect_uri)
        raise NotImplementedError
      end
    end

    # OAuth2 authentication and authorization provider
    #
    # Must be configured with {Config} using {OAuth2.with_config}.
    class Provider < Base
      auth_method :oauth2

      # Configure the OAuth2 provider
      # @param cfg [Config]
      def self.with_config(cfg)
        Module.new do
          define_singleton_method(:new) do |*args|
            Provider.new(*args, cfg)
          end
        end
      end

      # @return [String]
      attr_reader :authorize_path

      # @return [Config]
      attr_reader :config

      def initialize(server, v, cfg)
        @config = cfg.new(self, server, v)
        super(server, v)
      end

      def setup
        @server.allow_header(config.http_header)
      end

      def register_routes(sinatra, prefix)
        @authorize_path = File.join(prefix, 'authorize')
        @token_path = File.join(prefix, 'token')
        @revoke_path = File.join(prefix, 'revoke')

        base_url = config.base_url

        @authorize_url = File.join(base_url, @authorize_path)
        @token_url = File.join(base_url, @token_path)
        @revoke_url = File.join(base_url, @revoke_path)

        that = self

        sinatra.get @authorize_path do
          that.call_authorization_endpoint(self)
        end

        sinatra.post @authorize_path do
          that.call_authorization_endpoint(self)
        end

        sinatra.post @token_path do
          that.call_token_endpoint(self)
        end

        sinatra.post @revoke_path do
          that.call_revoke_endpoint(self)
        end
      end

      def authenticate(request)
        tokens = [
          request.params['access_token'],
          token_from_authorization_header(request),
          token_from_haveapi_header(request)
        ].select { |value| token_present?(value) }

        token =
          case tokens.length
          when 0
            nil
          when 1
            tokens.first
          else
            raise HaveAPI::Authentication::TokenConflict,
                  HaveAPI.t('haveapi.authentication.multiple_oauth2_tokens')
          end

        token && authenticate_access_token(request, token)
      rescue HaveAPI::AuthenticationError
        nil
      end

      def authenticate_access_token(request, token)
        config.find_user_by_access_token(request, token)
      rescue HaveAPI::AuthenticationError
        nil
      end

      def token_from_authorization_header(request)
        auth_header = Rack::Auth::AbstractRequest.new(request.env)

        return unless auth_header.provided? && !auth_header.parts.first.nil? && auth_header.scheme.to_s == 'bearer'

        auth_header.params
      rescue ArgumentError, EncodingError
        nil
      end

      def token_from_haveapi_header(request)
        request.env[header_to_env(config.http_header)]
      end

      def describe
        {
          description: HaveAPI.message('haveapi.authentication.oauth2.description'),
          http_header: config.http_header,
          authorize_url: @authorize_url,
          authorize_path: @authorize_path,
          token_url: @token_url,
          token_path: @token_path,
          revoke_url: @revoke_url,
          revoke_path: @revoke_path
        }
      end

      def authorization_endpoint(handler)
        Rack::OAuth2::Server::Authorize.new do |req, res|
          client = config.find_client_by_id(req.client_id)
          req.bad_request! if client.nil?

          res.redirect_uri = req.verify_redirect_uri!(client.redirect_uri)

          if req.post?
            auth_res = config.handle_post_authorize(
              sinatra_handler: handler,
              sinatra_request: handler.request,
              sinatra_params: handler.params,
              oauth2_request: req,
              oauth2_response: res,
              client:
            )

            if auth_res.nil? || auth_res.cancel
              # Authentication failed / cancel requested
              req.access_denied!
            elsif auth_res.authenticated && auth_res.complete
              # Authentication was successful
              case req.response_type
              when :code
                res.code = config.get_authorization_code(auth_res)
              when :token
                req.unsupported_response_type!
              end

              add_authorization_response_params(handler, req, res, auth_res)
              res.approve!
            end
          else
            auth_res = config.handle_get_authorize(
              sinatra_handler: handler,
              sinatra_request: handler.request,
              sinatra_params: handler.params,
              oauth2_request: req,
              oauth2_response: res,
              client:
            )

            if auth_res.nil?
              # We expect `config.handle_get_authorize` has sent response body
            elsif auth_res.cancel
              # Cancel the process
              req.access_denied!
            elsif auth_res.authenticated && auth_res.complete
              # Authentication was successful
              case req.response_type
              when :code
                res.code = config.get_authorization_code(auth_res)
              when :token
                req.unsupported_response_type!
              end

              add_authorization_response_params(handler, req, res, auth_res)
              res.approve!
            end
          end
        end
      end

      def token_endpoint(handler)
        Rack::OAuth2::Server::Token.new do |req, res|
          client = config.find_client_by_id(req.client_id)
          req.invalid_client! if client.nil? || !client.check_secret(req.client_secret)

          res.access_token =
            case req.grant_type
            when :authorization_code
              authorization = config.find_authorization_by_code(client, req.code)

              if authorization.nil? || !authorization.check_code_validity(req.redirect_uri)
                req.invalid_grant!
              end

              if authorization.code_challenge
                req.invalid_grant! unless authorization.code_challenge.is_a?(String)

                code_challenge_method = authorization.code_challenge_method || 'plain'
                req.invalid_grant! unless code_challenge_method.is_a?(String)

                req.verify_code_verifier!(
                  authorization.code_challenge,
                  code_challenge_method.to_sym
                )
              end

              access_token, expires_at, refresh_token = config.get_tokens(authorization, handler.request)

              bearer_token = Rack::OAuth2::AccessToken::Bearer.new(
                access_token:,
                expires_in: expires_at - Time.now
              )
              bearer_token.refresh_token = refresh_token if refresh_token
              bearer_token

            when :refresh_token
              authorization = config.find_authorization_by_refresh_token(client, req.refresh_token)

              if authorization.nil?
                req.invalid_grant!
              end

              access_token, expires_at, refresh_token = config.refresh_tokens(authorization, handler.request)

              bearer_token = Rack::OAuth2::AccessToken::Bearer.new(
                access_token:,
                expires_in: expires_at - Time.now
              )
              bearer_token.refresh_token = refresh_token if refresh_token
              bearer_token

            else # :password, :client_credentials
              req.unsupported_grant_type!
            end
        end
      end

      def revoke_endpoint(handler)
        RevokeEndpoint.new do |req, _res|
          req.invalid_client! if req.client_id.nil? || req.client_id.empty?
          req.invalid_client! if req.client_secret.nil? || req.client_secret.empty?

          client = config.find_client_by_id(req.client_id)
          req.invalid_client! if client.nil? || !client.check_secret(req.client_secret)

          ret = config.handle_post_revoke(
            handler.request,
            req.token,
            **revoke_kwargs(req, client)
          )

          case ret
          when :revoked
            # ok
          when :unsupported
            req.unsupported_token_type!
          else
            raise Rack::OAuth2::Server::Abstract::ServerError
          end
        end
      end

      def call_authorization_endpoint(handler)
        return invalid_request unless scalar_params?(
          handler.params,
          %w[client_id response_type redirect_uri state scope response_mode
             code_challenge code_challenge_method]
        )

        finish_oauth_errors do
          authorization_endpoint(handler).call(handler.request.env)
        end
      end

      def call_token_endpoint(handler)
        return invalid_request unless scalar_params?(
          handler.params,
          %w[grant_type client_id client_secret code redirect_uri refresh_token
             code_verifier client_assertion client_assertion_type]
        )

        finish_oauth_errors do
          token_endpoint(handler).call(handler.request.env)
        end
      end

      def call_revoke_endpoint(handler)
        return invalid_request unless scalar_params?(
          handler.params,
          %w[token token_type_hint client_id client_secret]
        )

        finish_oauth_errors do
          revoke_endpoint(handler).call(handler.request.env)
        end
      end

      private

      # Extend this response only. Rack::OAuth2 still owns the code, state,
      # response mode and verified redirect URI.
      module ThemeResponse
        attr_accessor :authorization_theme

        def protocol_params
          super.merge(theme: authorization_theme)
        end
      end

      def add_authorization_response_params(handler, request, response, auth_result)
        extra = config.authorization_response_params(
          sinatra_params: handler.params, oauth2_request: request, auth_result:
        )
        return unless extra.is_a?(Hash) && [[:theme], ['theme']].include?(extra.keys)

        theme = extra[:theme] || extra['theme']
        return unless %w[light dark auto].include?(theme)

        response.extend(ThemeResponse)
        response.authorization_theme = theme
      end

      def scalar_params?(params, names)
        names.all? do |name|
          value = params[name]
          value.nil? || value.is_a?(String)
        end
      end

      def finish_oauth_errors
        yield
      rescue Rack::OAuth2::Server::Abstract::Error => e
        begin
          e.finish
        rescue Rack::OAuth2::Server::Abstract::Error
          Rack::OAuth2::Server::Abstract::BadRequest.new(e.error, e.description).finish
        end
      rescue ArgumentError, EncodingError
        invalid_request
      end

      def invalid_request
        Rack::OAuth2::Server::Abstract::BadRequest.new(:invalid_request).finish
      end

      def revoke_kwargs(req, client)
        kwargs = { token_type_hint: req.token_type_hint }
        params = config.method(:handle_post_revoke).parameters

        if params.any? { |type, name| type == :keyrest || (type == :key && name == :client) }
          kwargs[:client] = client
        end

        kwargs
      end

      def header_to_env(header)
        "HTTP_#{header.upcase.gsub('-', '_')}"
      end

      def token_present?(value)
        value.is_a?(String) && !value.empty?
      end
    end
  end
end
