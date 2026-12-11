require 'fluent/plugin/filter'

require 'ipaddr'
require 'json'
unless {}.respond_to?(:dig)
  begin
    # backport_dig is faster than dig_rb so prefer backport_dig.
    # And Fluentd v1.0.1 uses backport_dig
    require 'backport_dig'
  rescue LoadError
    require 'dig_rb'
  end
end

module Fluent::Plugin
  class GeoipFilter < Fluent::Plugin::Filter
    Fluent::Plugin.register_filter('geoip', self)

    BACKEND_LIBRARIES = [:geoip, :geoip2_compat, :geoip2_c]

    REGEXP_PLACEHOLDER_SINGLE = /\A\$\{
                                  (?<geoip_key>-?[^\[\]]+)
                                    \[
                                      (?:(?<dq>")|(?<sq>'))
                                        (?<record_key>-?(?(<dq>)[^"{}]+|[^'{}]+))
                                      (?(<dq>)"|')
                                    \]
                                  \}\z/x
    REGEXP_PLACEHOLDER = /\$\{[^\}]+?\}/
    # In a JSON value: a placeholder, alone or in quotes, a JSON string, which
    # can have placeholders in it, or a comment, which can have a quote in it.
    REGEXP_JSON_PLACEHOLDER = %r{(?<quote>['"]?)(?<placeholder>#{REGEXP_PLACEHOLDER})\k<quote>|(?<string>"(?:#{REGEXP_PLACEHOLDER}|\\.|[^"\\])*+")|/\*.*?\*/|//[^\n]*}m

    GEOIP_KEYS = %w(city latitude longitude country_code3 country_code country_name dma_code area_code region)
    GEOIP2_COMPAT_KEYS = %w(city country_code country_name latitude longitude postal_code region region_name)

    helpers :compat_parameters, :inject, :record_accessor

    config_param :geoip_database, :string, default: File.expand_path('../../../data/GeoLiteCity.dat', __dir__)
    config_param :geoip2_database, :string, default: File.expand_path('../../../data/GeoLite2-City.mmdb', __dir__)
    config_param :geoip_lookup_keys, :array, value_type: :string, default: ["host"]
    config_param :geoip_lookup_key, :string, default: nil, deprecated: "Use geoip_lookup_keys instead"
    config_param :skip_adding_null_record, :bool, default: false
    config_param :backend_library, :enum, list: BACKEND_LIBRARIES, default: :geoip2_c

    def configure(conf)
      compat_parameters_convert(conf, :inject)
      super

      @map = {}
      if @geoip_lookup_key
        @geoip_lookup_keys = @geoip_lookup_key.split(/\s*,\s*/)
      end

      @geoip_lookup_keys.each do |key|
        if key.include?(".") && !key.start_with?("$")
          log.warn("#{key} is not treated as nested attributes")
        end
      end
      @geoip_lookup_accessors = @geoip_lookup_keys.map {|key| [key, record_accessor_create(key)] }.to_h

      if conf.keys.any? {|k| k =~ /^enable_key_/ }
        raise Fluent::ConfigError, "geoip: 'enable_key_*' config format is obsoleted. use <record></record> directive instead."
      end

      # <record></record> directive
      conf.elements.select { |element| element.name == 'record' }.each { |element|
        element.each_pair { |k, v|
          element.has_key?(k) # to suppress unread configuration warning
          # The v1 syntax has already removed the quotes, and any left are part
          # of the value. The v0 syntax keeps them, so remove them here.
          v = v[1..v.size-2] if !element.v1_config && quoted_value?(v)
          @map[k] = v
          validate_json = Proc.new {
            begin
              JSON.parse(replace_json_placeholders(v, Hash.new("dummy_text")), allow_duplicate_key: true, allow_comments: true)
            rescue JSON::ParserError => e
              message = "geoip: failed to parse '#{v}' as json."
              log.error message, error: e
              raise Fluent::ConfigError, message
            end
          }
          validate_json.call if json?(v)
        }
      }

      @placeholder_keys = @map.values.flat_map {|v| v.scan(REGEXP_PLACEHOLDER) }.uniq
      @placeholder_keys.each do |key|
        m = key.match(REGEXP_PLACEHOLDER_SINGLE)
        raise Fluent::ConfigError, "Invalid placeholder attributes: #{key}" unless m
        geoip_key = m[:geoip_key]
        case @backend_library
        when :geoip
          raise Fluent::ConfigError, "#{@backend_library}: unsupported key #{geoip_key}" unless GEOIP_KEYS.include?(geoip_key)
        when :geoip2_compat
          raise Fluent::ConfigError, "#{@backend_library}: unsupported key #{geoip_key}" unless GEOIP2_COMPAT_KEYS.include?(geoip_key)
        when :geoip2_c
          # Nothing to do.
          # We cannot define supported key(s) before we fetch values from GeoIP2 database
          # because geoip2_c can fetch any fields in GeoIP2 database.
        end
      end

      @geoip = load_database
    end

    def filter(tag, time, record)
      filtered_record = add_geoip_field(record)
      if filtered_record
        record = filtered_record
      end
      record = inject_values_to_record(tag, time, record)
      record
    end

    def multi_workers_ready?
      true
    end

    private

    def add_geoip_field(record)
      placeholder = create_placeholder(geolocate(get_address(record)))
      return record if @skip_adding_null_record && placeholder.values.first.nil?
      @map.each do |record_key, value|
        if value.match(REGEXP_PLACEHOLDER_SINGLE) #|| value.match(REGEXP_PLACEHOLDER_BRACKET_SINGLE)
          rewrited = placeholder[value]
        elsif json?(value)
          rewrited = parse_json(replace_json_placeholders(value, placeholder))
        else
          # Keep the quotes around a placeholder in a string.
          rewrited = value.gsub(REGEXP_PLACEHOLDER, placeholder)
        end
        record[record_key] = rewrited
      end
      record
    end

    # A placeholder in a JSON string with other text gives its value as text,
    # so that the string stays valid.
    def replace_json_placeholders(json, placeholder)
      json.gsub(REGEXP_JSON_PLACEHOLDER) {
        m = $~
        if m[:placeholder]
          # A key of an object must be a string, so give the value as text.
          next placeholder[m[:placeholder]].to_s.to_json if !m[:quote].empty? && json.match?(/\G\s*:/, m.end(0))
          placeholder[m[:placeholder]].to_json
        elsif m[:string]
          m[:string].gsub(REGEXP_PLACEHOLDER) {|key| placeholder[key].to_s.to_json[1..-2] }
        else
          m[0]
        end
      }
    end

    def json?(text)
      text.match(/\A\s*\[.*\]\s*\z/m) || text.match(/\A\s*\{.*\}\s*\z/m)
    end

    def quoted_value?(text)
      # to improbe compatibility with fluentd v1-config
      text.match(/(\A'.+'\z|\A".+"\z)/)
    end

    def parse_json(message)
      begin
        return JSON.parse(message, allow_duplicate_key: true, allow_comments: true)
      rescue JSON::ParserError => e
        log.info "geoip: failed to parse '#{message}' as json.", error_class: e.class, error: e.message
        return nil
      end
    end

    def get_address(record)
      address = {}
      @geoip_lookup_accessors.each do |field, accessor|
        address[field] = accessor.call(record)
      end
      address
    end

    def geolocate(addresses)
      geodata = {}
      addresses.each do |field, ip|
        geo = nil
        if ip
          if ip.respond_to?(:empty?) && ip.empty?
            log.warn "#{field} is empty string"
          elsif !ip.is_a?(String)
            # Not an IP address, so it is not found. Do not log the value.
            log.debug "geoip: #{field} is not a string", value_class: ip.class
          else
            geo = lookup(field, ip)
          end
        end
        geodata[field] = geo
      end
      geodata
    end

    def lookup(field, ip)
      if @geoip.respond_to?(:look_up)
        @geoip.look_up(ip)
      else
        @geoip.lookup(ip)
      end
    rescue => e
      raise unless not_ip_address_error?(e, ip)
      # The value is not an IP address, such as "-" or "1.2.3.4, 5.6.7.8",
      # so it is not found, as with the geoip backend. Do not log the value.
      log.debug "geoip: failed to look up #{field}", error_class: e.class, error: e.message
      nil
    end

    # Whether the lookup failed because the value is not an IP address.
    def not_ip_address_error?(error, ip)
      case @backend_library
      when :geoip2_c
        # geoip2_c raises ArgumentError for a value with a null byte.
        error.message.start_with?("getaddrinfo failed") ||
          (error.is_a?(ArgumentError) && ip.b.include?("\0"))
      when :geoip2_compat
        # geoip2_compat 0.0.3 reads mmdb_error, which libmaxminddb does not set
        # when getaddrinfo fails, so the message for "-" can be "lookup failed:
        # Unknown error code". The message is right for an IP address.
        error.message.include?("getaddrinfo failed") || !plain_ip_address?(ip)
      else
        false
      end
    end

    # An IPv4 or IPv6 address that getaddrinfo also reads as one, so without a
    # zone ID, a prefix length or brackets. The bytes are checked, so a value
    # with an invalid encoding does not raise.
    def plain_ip_address?(ip)
      ip = ip.b
      return false if ip.match?(%r{[%/\[\]]})
      IPAddr.new(ip)
      true
    rescue IPAddr::Error
      false
    end

    def create_placeholder(geodata)
      placeholder = {}
      @placeholder_keys.each do |placeholder_key|
        position = placeholder_key.match(REGEXP_PLACEHOLDER_SINGLE)
        next if position.nil? or geodata[position[:record_key]].nil?
        keys = [position[:record_key]] + position[:geoip_key].split('.').map(&:to_sym)
        value = geodata.dig(*keys)
        value = if [:latitude, :longitude].include?(keys.last)
                  value || 0.0
                else
                  value
                end
        placeholder[placeholder_key] = value
      end
      placeholder
    end

    def load_database
      case @backend_library
      when :geoip
        # geoip-c needs libGeoIP, so it is loaded only for this backend.
        require 'geoip'
        open_database(@geoip_database, SystemCallError) {|path| ::GeoIP::City.new(path, :memory, false) }
      when :geoip2_compat
        require 'geoip2_compat'
        open_database(@geoip2_database, GeoIP2Compat::Error) {|path| GeoIP2Compat.new(path) }
      when :geoip2_c
        require 'geoip2'
        open_database(@geoip2_database, GeoIP2::Error) {|path| GeoIP2::Database.new(path) }
      end
    rescue LoadError => e
      # Keep the message, because it shows a missing shared library such as
      # libGeoIP.so.1 even when the gem is installed.
      gem_name = @backend_library == :geoip ? "geoip-c" : @backend_library
      raise Fluent::ConfigError, "Cannot load #{gem_name} gem. (#{e.class}: #{e.message})"
    end

    # Opening fails when the file is missing, cannot be read or is not a
    # database. The geoip backend does not check the type of the file, so it
    # opens a file that is not a database and finds nothing.
    def open_database(path, error_class)
      yield path
    rescue error_class => e
      raise Fluent::ConfigError, "Cannot open the database #{path} with #{@backend_library}. (#{e.class}: #{e.message.dup.force_encoding(path.encoding).scrub})"
    end
  end
end
