module BoardTransfer
  # The private format uses SQLite's signed 64-bit range. Older forum
  # releases can store much smaller values, including unsigned MEDIUMINT.
  module Counter
    BITS = { "tinyint" => 8, "smallint" => 16, "mediumint" => 24, "int" => 32, "bigint" => 64 }.freeze
    MAX = 2**63 - 1

    def self.valid?(value) = value.is_a?(Integer) && value.between?(0, MAX)

    def self.limit(type)
      parsed = /\A([a-z]+)(?:\(\d+\))?( unsigned)?(?: zerofill)?\z/.match(type.to_s.downcase)
      bits = parsed && BITS[parsed[1]]
      raise Invalid, "Unsupported counter column type" unless bits
      (1 << (bits - (parsed[2] ? 0 : 1))) - 1
    end
  end
end
