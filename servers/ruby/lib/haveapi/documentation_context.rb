require 'haveapi/client_example'
require 'haveapi/i18n'

module HaveAPI
  class ClientExample
    # A request-local snapshot: never freeze or retain the server's shared help.
    class Context
      FIELDS = %i[version host base_url version_url description resource_path resource action_name action sample profile detail locale].freeze
      attr_reader(*FIELDS)

      def initialize(version:, host:, base_url:, version_url:, description:,
                     resource_path: [], resource: nil, action_name: nil, action: nil,
                     sample: nil, profile: nil, detail: :simple, locale: :en)
        @version = normalize(:version, version)
        @host = normalize(:host, host)
        @base_url = normalize(:base_url, base_url)
        @version_url = normalize(:version_url, version_url)
        @description = normalize(:description, description)
        @resource_path = normalize(:resource_path, resource_path)
        @resource = normalize(:resource, resource)
        @action_name = normalize(:action_name, action_name)
        @action = normalize(:action, action)
        @sample = normalize(:sample, sample)
        @profile = normalize(:profile, profile)
        @detail = normalize(:detail, detail)
        @locale = normalize(:locale, locale)
        @static_comments = {}
        freeze
      end

      def with(**changes)
        unless instance_of?(Context)
          return self.class.new(**FIELDS.to_h { |field| [field, public_send(field)] }, **changes)
        end

        unknown = changes.keys - FIELDS
        unless unknown.empty?
          raise ArgumentError, "unknown keyword#{'s' if unknown.length > 1}: #{unknown.map(&:inspect).join(', ')}"
        end

        # Unchanged fields are already owned snapshots; caller-supplied values
        # must still cross the same ownership boundary as initial construction.
        derived = dup
        changes.each do |field, value|
          derived.instance_variable_set("@#{field}", normalize(field, value))
        end
        derived.freeze
      end

      def documentation_message(key, default:, **values)
        ::I18n.t("haveapi.documentation.#{key}", locale:, default:, **values)
      end

      def example_comment(key, default:, **values)
        return documentation_message("comments.#{key}", default:, **values) unless values.empty? && key.is_a?(String) && default.is_a?(String)

        # Derived contexts share a single request. Keep translated prose local
        # to it and never cache caller-supplied interpolation values.
        cache_key = [locale, -key, -default]
        message = @static_comments[cache_key] ||= documentation_message("comments.#{key}", default:).dup.freeze
        message.dup
      end

      private

      def normalize(field, value)
        case field
        when :version, :host, :base_url, :version_url
          value.to_s.dup.freeze
        when :resource_path
          copy(value.map(&:to_s))
        when :action_name
          value.nil? ? nil : value.to_s.dup.freeze
        when :locale
          value.to_sym
        when :profile
          value
        when :detail
          raise ArgumentError, 'detail must be :simple or :thorough' unless %i[simple thorough].include?(value)

          value
        else
          copy(value)
        end
      end

      def copy(value)
        case value
        when Hash
          value.to_h { |key, item| [copy(key), copy(item)] }.freeze
        when Array
          value.map { |item| copy(item) }.freeze
        when String
          value.dup.freeze
        else
          value
        end
      end
    end
  end
end
