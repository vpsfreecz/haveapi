require 'haveapi/rust_client'
require 'date'

module HaveAPI::RustClient
  # Resolves the complete API client model before checking a request's authorized help.
  class Documentation
    include Model

    SIMPLE_DETAIL_LEVELS = [:simple].freeze
    DETAIL_LEVELS = %i[simple thorough].freeze

    class Unsupported < StandardError
      attr_reader :key, :default, :values

      def initialize(key, default:, **values)
        @key = key
        @default = default
        @values = values
        super(values.empty? ? default : format(default, values))
      end
    end

    def self.from_description(description:, api_version:, protocol_version:, mount_path:,
                              crate_name:, crate_version: nil, source: nil)
      # Snapshot validation needs a structural origin; requests use context URLs.
      snapshot = Snapshot.from_description(
        description: JSON.parse(JSON.generate(description)), api_version:, protocol_version:, mount_path:,
        source_url: "https://haveapi.invalid#{mount_path}v#{api_version}/", profile: 'server-documentation'
      )
      from_snapshot(snapshot:, crate_name:, crate_version:, source:)
    end

    def self.from_snapshot(snapshot:, crate_name:, crate_version: nil, source: nil)
      new(snapshot:, crate_name:, crate_version:, source:)
    end

    def self.validate_source(source)
      return nil if source.nil?
      raise Error, 'invalid Rust API client source' unless source.is_a?(Hash) && source.length == 2

      values = source.to_h { |key, value| [key.to_s, value] }
      url, revision = values.values_at('git', 'rev')
      unless values.keys.sort == %w[git rev] && url.is_a?(String) && !url.match?(/[\x00-\x20\x7f]/) &&
             revision.is_a?(String) && revision.match?(/\A[0-9a-fA-F]{40}\z/)
        raise Error, 'invalid Rust API client source'
      end

      uri = URI.parse(url)
      unless uri.is_a?(URI::HTTPS) && uri.host && !uri.host.empty? &&
             uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil?
        raise Error, 'invalid Rust API client source'
      end

      values.transform_values { |value| value.dup.freeze }.freeze
    rescue URI::InvalidURIError
      raise Error, 'invalid Rust API client source'
    end

    def initialize(snapshot:, config: nil, crate_name: nil, crate_version: nil, source: nil)
      if config
        raise Error, 'conflicting Rust API client package settings' unless crate_name.nil? && crate_version.nil?

        config = JSON.parse(Snapshot.canonical(config))
        Generator.validate_config(config)
        crate_name, crate_version = config.values_at('crate_name', 'crate_version')
      end
      Model.validate_package(crate_name:, crate_version:)
      @crate_name = crate_name.dup
      @crate_version = crate_version&.dup
      @source = self.class.validate_source(source)
      @snapshot = Snapshot.validate(JSON.parse(Snapshot.canonical(snapshot)))
      @ir = IR.new(@snapshot)
      @import = @crate_name.tr('-', '_')
      raise Error, 'crate name cannot be imported in Rust' if %w[crate self super].include?(@import)

      @import = "r##{@import}" if Naming::RESERVED.include?(@import)
      @ir.actions.each { |action| meta_parameters(action) }
      freeze_data([@snapshot, @crate_name, @crate_version, @source, @import, @ir.resources, @ir.actions])
    end

    def resolve(resource_path:, action_name:)
      @ir.actions.find do |action|
        action[:resource][:path] == resource_path.map(&:to_s) && action[:name] == action_name.to_s
      end
    end

    def render(kind:, context:, mode:, auth_method: nil, auth_description: nil)
      unsupported!('generated.rust.mode', default: 'Unsupported Rust execution mode.') unless %i[async blocking].include?(mode)
      unsupported!('generated.rust.version', default: 'The Rust API client targets a different API version.') unless context.version.to_s == @snapshot['api_version']

      source = case kind
               when :init then program(context, mode, [])
               when :auth then authentication(context, mode, auth_method, auth_description)
               when :example then example(context, mode)
               else unsupported!('generated.rust.section', default: 'Unsupported Rust documentation section.')
               end
      { status: :code, code: source.freeze }.freeze
    rescue Unsupported => e
      { status: :limitation, reason: documentation_message(e.key, context:, default: e.default, **e.values).freeze }.freeze
    end

    def detail_levels_for(kind:, context:, result:, mode:, auth_method: nil, auth_description: nil)
      result[:status] == :code && %i[init auth example].include?(kind) && %i[async blocking].include?(mode) ? DETAIL_LEVELS : SIMPLE_DETAIL_LEVELS
    end

    private

    def documentation_message(key, context:, default:, **values)
      if context.respond_to?(:documentation_message)
        context.documentation_message(key, default:, **values)
      else
        values.empty? ? default : format(default, values)
      end
    end

    def example_comment(key, context:, default:, **values)
      if context.respond_to?(:example_comment)
        context.example_comment(key, default:, **values)
      else
        values.empty? ? default : format(default, values)
      end
    end

    def comment_lines(text, prefix)
      return '' if text.empty?
      return "#{prefix}#{text}" unless text.match?(/[\r\n]/)

      text.gsub(/\r\n?/, "\n").split("\n", -1).map { |line| "#{prefix}#{line}" }.join("\n")
    end

    def failed_sample?(sample)
      sample['status'] == false || (sample['http_status'].is_a?(Integer) && sample['http_status'] >= 400)
    end

    def unsupported!(key, default:, **values)
      raise Unsupported.new(key, default:, **values)
    end

    def freeze_data(value, seen = {}.compare_by_identity)
      return if seen[value]

      seen[value] = true
      case value
      when Hash then value.each do |key, item|
        freeze_data(key, seen)
        freeze_data(item, seen)
      end
      when Array then value.each { |item| freeze_data(item, seen) }
      end
      value.freeze
    end

    def normalize(value)
      case value
      when Hash then value.to_h { |key, item| [key.to_s, normalize(item)] }
      when Array then value.map { |item| normalize(item) }
      when Symbol then value.to_s
      else value
      end
    end

    # Match normalize's last-insertion key semantics without visiting descendants.
    def normalized_members(value)
      value.is_a?(Hash) ? value.to_h { |key, item| [key.to_s, item] } : {}
    end

    def program(context, mode, body, credentials: [])
      dependencies = dependency_lines(mode)
      dependencies << '// cargo add tokio --features macros,rt-multi-thread' if mode == :async
      dependencies << '// cargo add serde_json'
      dependencies << comment_lines(example_comment('rust_blocking_context', default: 'Construct, use and drop this blocking client outside async runtime threads.', context:), '// ') if mode == :blocking
      client = mode == :blocking ? "#{@import}::blocking::Client" : "#{@import}::Client"
      lines = dependencies + ["use #{client};", '']
      lines << '#[tokio::main]' if mode == :async
      lines << "#{'async ' if mode == :async}fn main() -> Result<(), Box<dyn std::error::Error>> {"
      construction = "#{["Client::builder(#{literal(context.base_url)})", *credentials].join("\n    ")}\n    .build()"
      result_lines(context, 'api', construction, 'Client configuration failed').each do |line|
        lines << "    #{line.gsub("\n", "\n    ")}"
      end
      lines.concat((body.empty? ? ['let _ = &api;'] : body).map { |line| line.empty? ? '' : "    #{line}" })
      lines.push('    Ok(())', '}', '').join("\n")
    end

    def result_lines(context, name, expression, label)
      return ["let #{name} = #{expression}?;"] unless context.detail == :thorough

      ["let #{name} = match #{expression} {", "    Ok(#{name}) => #{name},", '    Err(error) => {',
       "        eprintln!(\"#{label}: {}\", error);",
       '        eprintln!("HTTP status: {:?}; timeout: {}", error.http_status(), error.is_timeout());',
       '        return Err(error.into());', '    }', '};']
    end

    def dependency_lines(mode)
      unless @source || @crate_version
        return ["// cargo add #{@crate_name}#{' --features blocking' if mode == :blocking}"]
      end

      fields = @source ? %w[git rev].map { |key| "#{key} = #{JSON.generate(@source.fetch(key))}" } : []
      fields << "version = #{JSON.generate(@crate_version)}" if @crate_version
      fields << 'features = ["blocking"]' if mode == :blocking
      ["// Cargo.toml: #{@crate_name} = { #{fields.join(', ')} }"]
    end

    def authentication(context, mode, method, description)
      provider = method.to_s
      providers = normalized_members(context.description)['authentication']
      live = normalized_members(providers)[provider]
      saved = @snapshot.fetch('description').fetch('authentication')[provider]
      unless live.is_a?(Hash) && saved
        unsupported!('generated.rust.authentication', default: 'This authentication provider is unavailable in the authorized Rust API client profile.')
      end
      live = normalize(live)
      unsupported!('generated.rust.authentication_description', default: 'The authentication description differs from the authorized help.') unless normalize(description) == live

      credentials = case provider
                    when 'basic'
                      ['.basic_auth("user", "secret")']
                    when 'token', 'oauth2'
                      unless saved['http_header'] == live['http_header']
                        unsupported!('generated.rust.authentication_header', default: 'The Rust API client authentication header differs from this API.')
                      end
                      setter = provider == 'token' ? 'token' : 'oauth2_token'
                      [".#{setter}(#{literal(provider == 'token' ? 'example-token' : 'example-access-token')})"]
                    else unsupported!('generated.rust.authentication_unsupported', default: 'This authentication provider is unsupported by the Rust client.')
                    end
      body = [comment_lines(example_comment('rust_credentials', default: 'Configure existing credentials only; building does not validate them with the server.', context:), '// '),
              'let _ = &api;']
      program(context, mode, body, credentials:)
    end

    def example(context, mode)
      saved = resolve(resource_path: context.resource_path, action_name: context.action_name)
      live = authorized_action(context)
      unsupported!('generated.rust.action', default: 'This action is unavailable in the authorized Rust API client profile.') unless saved && live
      sample = normalize(context.sample)
      unless sample.is_a?(Hash) && (%w[path_params request response errors].any? { |key| !sample[key].nil? } ||
                                    sample['status'] == false || (sample['http_status'] && sample['http_status'] != 200))
        unsupported!('generated.rust.structured_sample', default: 'This sample has no structured request or response to render.')
      end
      compatible_action!(saved, live, context)
      paths = sample['path_params'] || []
      unless paths.is_a?(Array) && paths.length == saved[:placeholders].length && paths.all? { |value| valid_path?(value) }
        unsupported!('generated.rust.path_parameters', default: 'The sample path arguments cannot be represented by this Rust API client.')
      end
      inputs = input_lines(saved, live, sample['request'])
      validate_response!(saved, live, sample['response']) unless sample['response'].nil?
      bound = saved[:resource][:bound].length
      call = "api.#{saved[:resource][:module]}(#{paths.take(bound).map { |value| literal(value) }.join(', ')})"
      call << ".#{saved[:method]}(#{paths.drop(bound).map { |value| literal(value) }.join(', ')})"
      call << inputs.fetch(:chain)
      send = mode == :async ? '.send().await' : '.send()'
      body = inputs.fetch(:before)
      if failed_sample?(sample)
        body += ["match #{call}#{send} {", '    Ok(_) => return Err("expected the documented request to fail".into()),',
                 '    Err(error) => {', '        eprintln!("HTTP status: {:?}", error.http_status());']
        if context.detail == :thorough
          body += ['        eprintln!("Request failed: {}; timeout: {}", error, error.is_timeout());',
                   comment_lines(example_comment('rust_diagnostics', default: 'Inspect these explicitly; server diagnostics can contain sensitive values.', context:), '        // '),
                   '        let _ = (error.server_message(), error.validation_errors());']
        end
        body += ['    }', '}']
      else
        body.concat(result_lines(context, 'response', "#{call}#{send}", 'Request failed'))
        body += ['let _ = response.http_status;', 'let _ = &response.meta;'] if context.detail == :thorough
        body.concat(output_lines(saved, sample['response']))
      end
      if saved[:desc]['blocking'] == true
        body << comment_lines(example_comment('rust_completion', default: 'Request success or a timeout does not establish completion of a server-side operation.', context:), '// ')
        if context.detail == :thorough
          body << comment_lines(example_comment('rust_action_state', default: 'Use only the separately documented action-state action; this API client has no automatic wait helper.', context:), '// ')
        end
      end
      credentials = action_credentials(saved, context)
      return program(context, mode, body, credentials:) if context.detail == :thorough

      enclosing = if mode == :async
                    comment_lines(example_comment('rust_async_function', default: 'Use inside an async function returning %{type}.', context:, type: 'Result<(), Box<dyn std::error::Error>>'), '// ')
                  else
                    comment_lines(example_comment('rust_sync_function', default: 'Use inside a synchronous function outside async runtime threads returning %{type}.', context:, type: 'Result<(), Box<dyn std::error::Error>>'), '// ')
                  end
      ([enclosing] + body + ['']).join("\n")
    end

    def action_credentials(action, context)
      return [] if action[:desc]['auth'] == false

      live = normalized_members(normalized_members(context.description)['authentication'])
      saved = @snapshot.fetch('description').fetch('authentication')
      if live.has_key?('basic') && saved.has_key?('basic')
        return ['.basic_auth("user", "secret")']
      end

      %w[token oauth2].each do |provider|
        advertised = live[provider]
        next unless advertised.is_a?(Hash) && saved[provider]
        next unless normalize(normalized_members(advertised)['http_header']) == saved[provider]['http_header']

        setter = provider == 'token' ? 'token' : 'oauth2_token'
        return [".#{setter}(#{literal(provider == 'token' ? 'example-token' : 'example-access-token')})"]
      end
      unsupported!('generated.rust.action_authentication', default: 'This action requires authentication unavailable in the authorized Rust API client profile.')
    end

    def authorized_action(context)
      resources = normalized_members(context.description)['resources']
      resource = nil
      context.resource_path.each do |name|
        resource = normalized_members(resources)[name.to_s]
        return nil unless resource.is_a?(Hash)

        resources = normalized_members(resource)['resources']
      end
      action = normalized_members(normalized_members(resource)['actions'])[context.action_name.to_s]
      normalize(action) if action.is_a?(Hash)
    end

    def compatible_action!(saved, live, context)
      mount = URI.parse(context.base_url).path
      mount = '/' if mount.empty?
      mount += '/' unless mount.end_with?('/')
      unless live['method'] == saved[:desc]['method'] && live['path'] == mount + saved[:route] &&
             (live['auth'] == false) == (saved[:desc]['auth'] == false)
        unsupported!('generated.rust.route', default: 'The Rust API client route or HTTP method differs from this API action.')
      end
      %w[input output].each do |direction|
        saved_io = saved[direction.to_sym]
        live_io = live[direction]
        next if empty_io?(saved_io && saved_io[:desc]) && empty_io?(live_io)

        unless saved_io && live_io && saved_io[:desc]['layout'] == live_io['layout'] &&
               saved_io[:desc]['namespace'] == live_io['namespace'] && saved_io[:desc]['format'] == live_io['format']
          unsupported!('generated.rust.layout', default: 'The Rust API client input or output layout differs from this API action.')
        end
      end
      %i[global_input object_input].each do |key|
        next unless saved[key] && saved[key][:parameters].any? { |parameter| parameter[:desc]['required'] == true }

        unsupported!('generated.rust.action_metadata', default: 'This Rust API client action requires metadata that is absent from the sample.')
      end
      %w[global object].each do |role|
        if live.dig('meta', role, 'input', 'parameters')&.any? { |_name, parameter| parameter['required'] == true }
          unsupported!('generated.rust.sample_metadata', default: 'This action requires metadata that is absent from the sample.')
        end
      end
    end

    def empty_io?(io)
      io.nil? || io == { 'parameters' => {} }
    end

    def input_lines(saved, live, request)
      io = saved[:input]
      if io.nil?
        unsupported!('generated.rust.input', default: 'This Rust API client action cannot represent the sample input.') unless request.nil? || request == {}
        return { before: [], chain: '' }
      end
      list = io[:layout].end_with?('_list')
      unsupported!('generated.rust.get_list', default: 'Rust GET requests do not support list input.') if list && saved[:desc]['method'] == 'GET'
      values = if request.nil?
                 list ? [] : {}
               else
                 request
               end
      unless list ? values.is_a?(Array) && values.all?(Hash) : values.is_a?(Hash)
        unsupported!('generated.rust.input_layout', default: 'The sample input does not match the Rust API client layout.')
      end
      objects = list ? values : [values]
      objects.each { |object| validate_object!(io, live['input'], object, required: true, method: saved[:desc]['method']) }
      return { before: [], chain: setter_chain(io, values) } unless list

      input = "#{@import}::resources::#{saved[:resource][:module]}::#{saved[:method]}::Input"
      lines = ['let input = vec![']
      objects.each do |object|
        lines << "    #{input} {"
        object.each do |name, value|
          parameter = io[:parameters].find { |item| item[:name] == name }
          value_code = value.nil? ? "#{@import}::InputValue::Null" : "#{@import}::InputValue::Value(#{typed_literal(parameter, value)})"
          lines << "        #{parameter[:field]}: #{value_code},"
        end
        lines << '        ..Default::default()'
        lines << '    },'
      end
      lines << '];'
      { before: lines, chain: '.input(input)' }
    end

    def validate_object!(saved_io, live_io, object, required:, method: nil)
      live_params = live_io && live_io.fetch('parameters', {})
      object.each do |name, value|
        parameter = saved_io[:parameters].find { |item| item[:name] == name }
        live_parameter = live_params && live_params[name]
        unless parameter && live_parameter && compatible_parameter?(parameter[:desc], live_parameter)
          unsupported!('generated.rust.parameter', default: 'A sample parameter is unavailable or has changed in this Rust API client.')
        end
        unless valid_value?(parameter[:desc], value, output: !required)
          unsupported!('generated.rust.value', default: 'A sample value cannot be represented by this Rust API client.')
        end
        if method == 'GET' && parameter[:desc]['type'] == 'Custom' && (value.is_a?(Hash) || value.is_a?(Array))
          unsupported!('generated.rust.get_custom', default: 'Rust GET requests do not support nested Custom query values.')
        end
      end
      return unless required

      [saved_io[:desc].fetch('parameters'), live_params || {}].each do |parameters|
        if parameters.any? { |name, desc| desc['required'] == true && !object.has_key?(name) }
          unsupported!('generated.rust.required_input', default: 'The sample omits a required Rust API client input.')
        end
      end
    end

    def compatible_parameter?(saved, live)
      %w[type resource value_id value_label].all? { |key| saved[key] == live[key] } &&
        %w[nullable required].all? { |key| (saved[key] == true) == (live[key] == true) }
    end

    def valid_value?(desc, value, output: false)
      return output || desc['nullable'] == true if value.nil?

      case desc['type']
      when 'String', 'Text' then value.is_a?(String)
      when 'Datetime' then value.is_a?(String) || value.is_a?(Time) || value.is_a?(DateTime)
      when 'Integer' then value.is_a?(Integer) && value.between?(-(2**63), (2**63) - 1)
      when 'Resource'
        output ? value.is_a?(Hash) : value.is_a?(Integer) && value.between?(0, (2**63) - 1)
      when 'Float' then value.is_a?(Numeric) && value.real? && value.finite? && value.to_f.finite?
      when 'Boolean' then [true, false].include?(value)
      when 'Custom' then json_value?(value)
      else false
      end
    end

    def json_value?(value)
      case value
      when Hash then value.all? { |key, item| key.is_a?(String) && json_value?(item) }
      when Array then value.all? { |item| json_value?(item) }
      when String, Integer, TrueClass, FalseClass, NilClass then true
      when Float then value.finite?
      else false
      end
    end

    def valid_path?(value)
      (value.is_a?(String) || value.is_a?(Integer)) && !value.to_s.empty? && !%w[. ..].include?(value.to_s)
    end

    def setter_chain(io, object)
      object.map do |name, value|
        parameter = io[:parameters].find { |item| item[:name] == name }
        value.nil? ? ".#{parameter[:field]}_null()" : ".#{parameter[:field]}(#{typed_literal(parameter, value)})"
      end.join
    end

    def typed_literal(parameter, value)
      case rust_type(parameter)
      when 'String' then "#{literal(value.respond_to?(:iso8601) ? value.iso8601 : value)}.to_owned()"
      when 'i64' then value == -(2**63) ? 'i64::MIN' : "#{value}_i64"
      when 'f64' then "#{value.to_f}_f64"
      when 'bool' then value.to_s
      when 'serde_json::Value' then "serde_json::from_str::<serde_json::Value>(#{literal(JSON.generate(value))})?"
      end
    end

    def validate_response!(saved, live, response)
      io = saved[:output]
      unless io
        unsupported!('generated.rust.response', default: 'The sample response does not match this Rust API client.') unless response == {}
        return
      end
      list = io[:layout].end_with?('_list')
      unless list ? response.is_a?(Array) && response.all?(Hash) : response.is_a?(Hash)
        unsupported!('generated.rust.response_layout', default: 'The sample response does not match this Rust API client layout.')
      end
      (list ? response : [response]).each { |object| validate_object!(io, live['output'], object, required: false) }
    end

    def output_lines(action, response)
      return [] unless action[:output] && response

      list = action[:output][:layout].end_with?('_list')
      names = (list ? response : [response]).flat_map(&:keys).uniq
      lines = list ? ['for item in &response.output {'] : []
      names.each do |name|
        parameter = action[:output][:parameters].find { |item| item[:name] == name }
        target = list ? 'item' : 'response.output'
        lines << "#{'    ' if list}println!(\"{:?}\", &#{target}.#{parameter[:field]});"
      end
      lines << '}' if list
      lines
    end

    def literal(value)
      Naming.literal(value)
    end
  end
end
