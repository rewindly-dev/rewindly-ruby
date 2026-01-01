# frozen_string_literal: true

module Rewindly
  # Database type constants
  module DBType
    MYSQL = :mysql
    POSTGRESQL = :postgres
    SQLITE = :sqlite

    # Returns the default database port for the given type.
    def self.default_port(type)
      case type
      when SQLITE then nil
      when POSTGRESQL then 5432
      else 3306
      end
    end

    # Returns the default proxy port for the given type.
    def self.default_proxy_port(type)
      case type
      when SQLITE then 16_300 # Session identifier only; no TCP listener.
      when POSTGRESQL then 15_432
      else 13_306
      end
    end
  end
end
