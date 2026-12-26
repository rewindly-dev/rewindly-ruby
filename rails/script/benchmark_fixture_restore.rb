# frozen_string_literal: true

# DATABASE_URL=postgresql://... ruby script/benchmark_fixture_restore.rb
# Measure steady-state SQL only, using temporary tables on one connection.
require "pg"
require "benchmark"

def self.prepare_restores(db)
  values = db.exec("SELECT * FROM items ORDER BY id").map do |row|
    "(#{row['id']}, #{db.escape_literal(row['payload'])})"
  end
  db.prepare("full", <<~SQL)
    INSERT INTO items VALUES #{values.join(',')}
    ON CONFLICT (id) DO UPDATE SET payload = excluded.payload
    WHERE items.payload IS DISTINCT FROM excluded.payload
  SQL
  db.prepare("diff", <<~SQL)
    INSERT INTO items
    SELECT b.* FROM baseline b LEFT JOIN items t USING (id)
    WHERE t.id IS NULL OR t.payload IS DISTINCT FROM b.payload
    ON CONFLICT (id) DO UPDATE SET payload = excluded.payload
  SQL
end

def self.measure_restore(db, changed, name, round, samples)
  db.exec("DELETE FROM items WHERE id <= #{changed / 2}")
  db.exec("UPDATE items SET payload = NULL WHERE id <= #{changed}")
  elapsed = Benchmark.realtime { db.exec_prepared(name) }
  samples << (elapsed * 1000) if round.positive?
  mismatch = db.exec(<<~SQL)
    (TABLE items EXCEPT TABLE baseline) UNION ALL (TABLE baseline EXCEPT TABLE items)
  SQL
  raise "restore mismatch" unless mismatch.ntuples.zero?
end

def self.measure_restores(db, changed)
  times = { "full" => [], "diff" => [] }
  12.times do |round|
    order = times.keys
    order.reverse! if round.odd?
    order.each do |name|
      measure_restore(db, changed, name, round, times.fetch(name))
    end
  end
  times
end

db = PG.connect(ENV.fetch("DATABASE_URL"))
db.exec("CREATE TEMP TABLE items (id bigint PRIMARY KEY, payload text)")
db.exec("CREATE TEMP TABLE baseline (LIKE items INCLUDING ALL)")
db.exec("SET search_path TO pg_temp")
[64, 1024, 16_384].each do |size|
  db.exec("TRUNCATE items, baseline")
  db.exec("INSERT INTO items SELECT i, md5(i::text) FROM generate_series(1, #{size}) AS i")
  snapshot = Benchmark.realtime { db.exec("INSERT INTO baseline SELECT * FROM items") }
  db.exec("ANALYZE items; ANALYZE baseline")
  prepare_restores(db)
  puts format("rows=%<rows>d snapshot_ms=%<ms>.3f", rows: size, ms: snapshot * 1000)
  [1, size / 10, size].each do |changed|
    times = measure_restores(db, changed)
    puts "changed=#{changed} median_ms=#{times.transform_values { |t| t.sort[t.size / 2].round(3) }}"
  end
  db.exec("DEALLOCATE ALL")
end
db.close
