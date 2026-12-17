# frozen_string_literal: true

# ActiveRecord integration tests for the NusaDB adapter, against a real server.
# Run: NUSADB_SERVER_BIN=/path/to/nusadb-server ruby test/test_activerecord.rb
# Skipped automatically if ActiveRecord is not installed.

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require_relative "server"

begin
  require "logger" # ActiveSupport 7.0 uses Logger before it requires it
  require "active_record"
  require "active_record/connection_adapters/nusadb_adapter"
  HAVE_AR = true
rescue LoadError
  HAVE_AR = false
end

def with_server(&block)
  unless TestServer.available?
    warn "SKIP: #{TestServer.unavailable_reason}"
    return
  end

  TestServer.with(&block)
end

passed = 0
failed = 0

def check(name)
  $checks += 1
  yield
  print "ok   - #{name}\n"
  true
rescue StandardError => e
  warn "FAIL - #{name}\n      #{e.class}: #{e.message}"
  false
end

unless HAVE_AR
  warn "SKIP: ActiveRecord not installed"
  exit 0
end

$checks = 0
with_server do |port|
  ActiveRecord::Base.establish_connection(
    adapter: "nusadb", host: "127.0.0.1", port: port, username: "u", database: "nusadb"
  )

  # An explicit-key model (the server has no auto-increment).
  ar_class = Class.new(ActiveRecord::Base) do
    self.table_name = "ar_products"
    self.primary_key = "id"
  end
  Object.const_set(:ArProduct, ar_class) unless Object.const_defined?(:ArProduct)

  passed += 1 if check("migrate creates the table") do
    ActiveRecord::Schema.define do
      create_table :ar_products, id: false do |t|
        t.integer :id, null: false
        t.string :name
        t.integer :price
      end
    end
    raise "table missing" unless ActiveRecord::Base.connection.table_exists?("ar_products")
  end

  passed += 1 if check("create and read via the ORM") do
    ArProduct.create!(id: 1, name: "alice", price: 10)
    ArProduct.create!(id: 2, name: "bob", price: 20)
    raise "wrong count" unless ArProduct.count == 2
    raise "wrong name" unless ArProduct.find(1).name == "alice"
    names = ArProduct.order(:id).pluck(:name)
    raise "wrong order #{names.inspect}" unless names == %w[alice bob]
  end

  passed += 1 if check("update and delete via the ORM") do
    p = ArProduct.find(1)
    p.update!(price: 15)
    raise "update failed" unless ArProduct.find(1).price == 15
    ArProduct.find(2).destroy
    raise "delete failed" unless ArProduct.count == 1
  end

  passed += 1 if check("transaction rolls back") do
    begin
      ArProduct.transaction do
        ArProduct.create!(id: 99, name: "temp")
        raise ActiveRecord::Rollback
      end
    end
    raise "rollback failed" if ArProduct.exists?(99)
  end

  passed += 1 if check("primary_keys introspection (single + composite)") do
    conn = ActiveRecord::Base.connection
    # A model over a table with a real PRIMARY KEY must auto-detect it (no explicit primary_key).
    conn.execute("CREATE TABLE ar_pk_one (id INT NOT NULL, name TEXT, PRIMARY KEY (id))")
    auto = Class.new(ActiveRecord::Base) { self.table_name = "ar_pk_one" }
    raise "single PK #{auto.primary_key.inspect}" unless auto.primary_key == "id"

    conn.execute("CREATE TABLE ar_pk_two (a INT NOT NULL, b INT NOT NULL, note TEXT, PRIMARY KEY (a, b))")
    pks = conn.primary_keys("ar_pk_two")
    raise "composite PK #{pks.inspect}" unless pks == %w[a b]
  end

  passed += 1 if check("limit / offset paginate, where + aggregates") do
    [[10, 100], [11, 200], [12, 300], [13, 400]].each do |id, price|
      ArProduct.create!(id: id, name: "p#{id}", price: price)
    end
    scope = ArProduct.where("id >= 10")
    page = scope.order(:id).limit(2).offset(1).pluck(:id)
    raise "pagination #{page.inspect}" unless page == [11, 12]
    raise "count" unless scope.where("price >= 200").count == 3
    raise "sum" unless scope.sum(:price) == 1000
    raise "min" unless scope.minimum(:price) == 100
    raise "max" unless scope.maximum(:price) == 400
    raise "avg" unless scope.average(:price).to_f == 250.0
  end

  passed += 1 if check("joins across tables") do
    ActiveRecord::Schema.define do
      create_table :ar_categories, id: false do |t|
        t.integer :id, null: false
        t.string :label
      end
      create_table :ar_items, id: false do |t|
        t.integer :id, null: false
        t.integer :category_id
        t.string :name
      end
    end
    cat = Class.new(ActiveRecord::Base) { self.table_name = "ar_categories"; self.primary_key = "id" }
    item = Class.new(ActiveRecord::Base) { self.table_name = "ar_items"; self.primary_key = "id" }
    Object.const_set(:ArCategory, cat) unless Object.const_defined?(:ArCategory)
    Object.const_set(:ArItem, item) unless Object.const_defined?(:ArItem)
    ArCategory.create!(id: 1, label: "fruit")
    ArCategory.create!(id: 2, label: "veg")
    ArItem.create!(id: 1, category_id: 1, name: "apple")
    ArItem.create!(id: 2, category_id: 2, name: "kale")
    ArItem.create!(id: 3, category_id: 99, name: "orphan")
    rows = ArItem.joins("JOIN ar_categories ON ar_categories.id = ar_items.category_id")
                 .order("ar_items.id")
                 .pluck("ar_items.name", "ar_categories.label")
    raise "join #{rows.inspect}" unless rows == [%w[apple fruit], %w[kale veg]]
  end


  conn = ActiveRecord::Base.connection

  passed += 1 if check("a standard migration numbers rows and relates them") do
    ActiveRecord::Schema.define do
      create_table :ar_authors do |t|
        t.string :name, limit: 20, null: false
        t.integer :lock_version, default: 0, null: false
        t.timestamps
      end
      create_table :ar_books do |t|
        t.references :ar_author, foreign_key: true
        t.string :title
      end
      add_index :ar_authors, :name, unique: true
    end
    author_class = Class.new(ActiveRecord::Base) do
      self.table_name = "ar_authors"
      has_many :books, class_name: "ArBook", foreign_key: "ar_author_id", dependent: :destroy
    end
    Object.const_set(:ArAuthor, author_class)
    book_class = Class.new(ActiveRecord::Base) do
      self.table_name = "ar_books"
      belongs_to :ar_author, class_name: "ArAuthor"
    end
    Object.const_set(:ArBook, book_class)

    raise "primary key #{ArAuthor.primary_key.inspect}" unless ArAuthor.primary_key == "id"

    ann = ArAuthor.create!(name: "ann")
    bob = ArAuthor.create!(name: "bob")
    raise "ids #{[ann.id, bob.id].inspect}" unless ann.id.is_a?(Integer) && bob.id == ann.id + 1
    raise "timestamps" unless ann.reload.created_at.is_a?(Time)

    ann.books.create!(title: "one")
    ann.books.create!(title: "two")
    raise "has_many" unless ArAuthor.find(ann.id).books.order(:id).pluck(:title) == %w[one two]
    raise "belongs_to" unless ArBook.find_by(title: "two").ar_author.name == "ann"
    raise "includes" unless ArAuthor.includes(:books).order(:id).map { |a| a.books.size } == [2, 0]

    copy = ArAuthor.find(bob.id)
    bob.update!(name: "bobby")
    stale = begin
      copy.update!(name: "robert")
      false
    rescue ActiveRecord::StaleObjectError
      true
    end
    raise "optimistic locking" unless stale

    ann.destroy
    raise "dependent destroy" unless ArBook.count.zero?
  end

  passed += 1 if check("server errors become ActiveRecord's error classes") do
    expect_raise = lambda do |klass, &block|
      block.call
      raise "#{klass} was not raised"
    rescue klass
      nil
    end
    expect_raise.call(ActiveRecord::RecordNotUnique) { ArAuthor.create!(name: "bobby") }
    expect_raise.call(ActiveRecord::NotNullViolation) { ArAuthor.insert_all!([{ name: nil }]) }
    expect_raise.call(ActiveRecord::InvalidForeignKey) { ArBook.create!(title: "x", ar_author_id: 999_999) }
    expect_raise.call(ActiveRecord::ValueTooLong) { ArAuthor.create!(name: "x" * 30) }
    raise "connection still usable" unless ArAuthor.count == 1
  end

  passed += 1 if check("insert_all and upsert_all") do
    ActiveRecord::Schema.define do
      create_table :ar_tags do |t|
        t.string :name, null: false
        t.integer :uses, default: 0
        t.timestamps
      end
      add_index :ar_tags, :name, unique: true
    end
    tag = Class.new(ActiveRecord::Base) { self.table_name = "ar_tags" }
    Object.const_set(:ArTag, tag)
    now = Time.now
    ids = ArTag.insert_all([{ name: "a", uses: 1, created_at: now, updated_at: now },
                            { name: "b", uses: 1, created_at: now, updated_at: now }]).rows.flatten
    raise "returned ids #{ids.inspect}" unless ids.size == 2 && ids.all? { |id| id.is_a?(Integer) }
    ArTag.insert_all([{ name: "a", uses: 9, created_at: now, updated_at: now }], unique_by: :name)
    raise "skipped duplicate" unless ArTag.find_by(name: "a").uses == 1
    ArTag.upsert_all([{ name: "a", uses: 5 }, { name: "c", uses: 3 }], unique_by: :name)
    got = ArTag.order(:name).pluck(:name, :uses)
    raise "upsert #{got.inspect}" unless got == [["a", 5], ["b", 1], ["c", 3]]
  end

  passed += 1 if check("json, binary, uuid, decimal and time values round trip") do
    ActiveRecord::Schema.define do
      create_table :ar_values do |t|
        t.json :doc
        t.binary :blob
        t.uuid :token
        t.decimal :price, precision: 12, scale: 2
        t.datetime :at
        t.boolean :flag, default: false
        t.date :day
        t.float :ratio
      end
    end
    values = Class.new(ActiveRecord::Base) { self.table_name = "ar_values" }
    Object.const_set(:ArValue, values)
    blob = "\x00\xff'\\ bytes".b
    at = Time.utc(2026, 1, 2, 3, 4, 5, 123_456)
    row = ArValue.create!(doc: { "a" => [1, "two"], "n" => nil }, blob: blob,
                          token: "550e8400-e29b-41d4-a716-446655440000", price: BigDecimal("12.34"),
                          at: at, day: Date.new(2026, 1, 2), ratio: 0.1 + 0.2)
    ArValue.create!(doc: "just text")
    back = ArValue.find(row.id)
    raise "json #{back.doc.inspect}" unless back.doc == { "a" => [1, "two"], "n" => nil }
    raise "json text" unless ArValue.last.doc == "just text"
    raise "binary" unless back.blob == blob
    raise "uuid" unless back.token == "550e8400-e29b-41d4-a716-446655440000"
    raise "decimal" unless back.price == BigDecimal("12.34")
    raise "time #{back.at.inspect}" unless back.at == at
    raise "default flag" unless back.flag == false
    raise "date" unless back.day == Date.new(2026, 1, 2)
    raise "float" unless back.ratio == 0.1 + 0.2
    raise "where binary" unless ArValue.where(blob: blob).count == 1
    types = ArValue.columns_hash.transform_values(&:type)
    want = { "doc" => :json, "blob" => :binary, "token" => :uuid, "price" => :decimal, "at" => :datetime,
             "flag" => :boolean, "day" => :date, "ratio" => :float }
    raise "column types #{types.inspect}" unless want.all? { |name, type| types[name] == type }
  end

  passed += 1 if check("nested transactions use savepoints") do
    ArTag.transaction do
      ArTag.create!(name: "outer")
      ArTag.transaction(requires_new: true) do
        ArTag.create!(name: "inner")
        raise ActiveRecord::Rollback
      end
      begin
        ArTag.transaction(requires_new: true) { ArTag.create!(name: "a") }
      rescue ActiveRecord::RecordNotUnique
        nil # the savepoint is rolled back, the outer transaction goes on
      end
    end
    raise "savepoints" unless ArTag.where(name: %w[outer inner]).pluck(:name) == ["outer"]
  end

  passed += 1 if check("a transaction whose statement failed is not reported as saved") do
    before = ArTag.count
    raised = begin
      ArTag.transaction do
        ArTag.create!(name: "kept?")
        begin
          ArTag.create!(name: "a")
        rescue ActiveRecord::RecordNotUnique
          nil
        end
      end
      false
    rescue ActiveRecord::StatementInvalid
      true
    end
    raise "commit did not raise" unless raised
    raise "rows were saved" unless ArTag.count == before
  end

  passed += 1 if check("schema changes and the schema dump") do
    ActiveRecord::Schema.define do
      create_table :ar_changes do |t|
        t.string :code, limit: 8
        t.integer :qty
      end
      add_index :ar_changes, :code
      rename_column :ar_changes, :qty, :quantity
      change_column_default :ar_changes, :quantity, 7
      change_column_null :ar_changes, :quantity, false, 0
      change_column :ar_changes, :code, :string, limit: 16
      add_foreign_key :ar_books, :ar_tags, column: :id, on_delete: :cascade, name: "fk_books_tags"
      remove_foreign_key :ar_books, name: "fk_books_tags"
      rename_table :ar_changes, :ar_changed
    end
    column = conn.columns("ar_changed").find { |c| c.name == "quantity" }
    # 8.1 casts the default; earlier versions keep its text.
    raise "default #{column.default.inspect}" unless column.default.to_s == "7"
    raise "not null" unless column.null == false
    raise "limit" unless conn.columns("ar_changed").find { |c| c.name == "code" }.limit == 16
    conn.remove_index :ar_changed, :code
    raise "remove_index" unless conn.indexes("ar_changed").empty?

    require "stringio"
    io = StringIO.new
    pool = ActiveRecord::Base.respond_to?(:connection_pool) ? ActiveRecord::Base.connection_pool : conn
    begin
      ActiveRecord::SchemaDumper.dump(pool, io)
    rescue NoMethodError, ArgumentError
      ActiveRecord::SchemaDumper.dump(conn, io)
    end
    dump = io.string
    [
      'create_table "ar_authors", force: :cascade do |t|',
      't.string "name", limit: 20, null: false',
      't.index ["name"], name: "index_ar_authors_on_name", unique: true',
      'create_table "ar_values"',
      't.json "doc"',
      't.binary "blob"',
      't.uuid "token"',
      't.decimal "price", precision: 12, scale: 2',
      'add_foreign_key "ar_books", "ar_authors"'
    ].each { |line| raise "dump lacks #{line}\n#{dump}" unless dump.include?(line) }

    # The dump loads again.
    conn.drop_table :ar_books, force: :cascade
    conn.drop_table :ar_authors, force: :cascade
    eval(dump.sub(/\A.*?(?=ActiveRecord::Schema)/m, "")) # rubocop:disable Security/Eval
    raise "reloaded" unless conn.table_exists?("ar_books") && conn.foreign_keys("ar_books").size == 1
    raise "version" unless conn.select_value("SELECT count(*) FROM schema_migrations").positive?
  end

  passed += 1 if check("a broken connection is replaced") do
    conn.execute("CREATE TABLE ar_alive (id INT)")
    conn.execute("INSERT INTO ar_alive VALUES (1)")
    raw = conn.raw_connection
    raw.instance_variable_get(:@transport).close # the network goes away
    begin
      ActiveRecord::Base.connection.select_value("SELECT count(*) FROM ar_alive")
    rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid
      nil # the statement that found out
    end
    ActiveRecord::Base.connection.verify!
    raise "reconnected" unless ActiveRecord::Base.connection.select_value("SELECT count(*) FROM ar_alive") == 1

  end
  failed = $checks - passed
end

puts "\n#{passed} passed, #{failed} failed"
exit(failed.zero? ? 0 : 1)
