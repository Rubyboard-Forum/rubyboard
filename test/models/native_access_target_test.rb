require "test_helper"

class NativeAccessTargetTest < ActiveSupport::TestCase
  class Schema
    Result = Struct.new(:rows)
    attr_reader :table_names, :fields, :local_options
    attr_accessor :guest

    def initialize
      @table_names = %w[acl_options acl_groups groups boards membergroups forumpermissions usergroups]
      @fields = {
        "forums" => %w[forum_password password],
        "boards" => %w[member_groups],
        "forumpermissions" => %w[canview canviewthreads]
      }
      @local_options = %w[f_read f_list]
      @guest = true
    end

    def query(sql)
      case sql
      when /SELECT COLUMN_NAME/
        Result.new(@fields.fetch(sql[/\{prefix\}(\w+)'/, 1]).map { |column| [column] })
      when /SELECT auth_option /
        Result.new(@local_options.map { |option| [option] })
      when /SELECT 1 FROM/
        Result.new(guest ? [[1]] : [])
      else
        raise "Unexpected access check"
      end
    end
  end

  def verify(engine, db)
    BoardMove::NativeAccessTarget.new(db, engine).verify_destination!
  end

  test "incomplete permission schemas stop the private transfer" do
    { "phpbb33" => "acl_groups", "smf21" => "membergroups", "mybb18" => "forumpermissions" }.each do |engine, table|
      db = Schema.new
      verify(engine, db)
      db.table_names.delete(table)
      error = assert_raises(BoardTransfer::Invalid) { verify(engine, db) }
      assert_includes error.message, table
    end
  end

  test "missing read protection, password fields or default groups stop the private transfer" do
    db = Schema.new
    db.fields["forums"].clear
    db.fields["boards"].clear
    BoardMove::ENGINES.each { |engine| assert_raises(BoardTransfer::Invalid) { verify(engine, db) } }

    db = Schema.new
    db.local_options.delete("f_read")
    db.fields["forumpermissions"].delete("canview")
    %w[phpbb30 mybb18].each { |engine| assert_raises(BoardTransfer::Invalid) { verify(engine, db) } }

    db = Schema.new
    db.guest = false
    %w[phpbb33 mybb18].each { |engine| assert_raises(BoardTransfer::Invalid) { verify(engine, db) } }
  end
end
