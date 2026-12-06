# frozen_string_literal: true

require 'digest'
require 'sqlite3'

module Oxidized
  module API
    class RouterOSAudit
      PAGE_SIZE = 50
      HEADER = 'OXIDIZED-AUDIT-BEGIN|'
      FOOTER = 'OXIDIZED-AUDIT-END'
      ENTRY = /\AOXIDIZED-AUDIT\|(?<id>\*[\da-f]+)\|(?<time>[^|]+)\|(?<message>.+)\z/i
      COMMAND_SUFFIX = %r{ \((?:\*?[\da-f]+ = )?/.*\z}i
      CHANGE = /\A(?<action>.+?) by(?: (?<actor>.*))?\z/
      PROXIED_SESSION = %r{\A(?:[^/\s:@]+/)?tcp-msg\([^)]+\):.*/romon-msg:}i
      SESSION_ACTOR = %r{\A(?:[^/\s:@]+/)?(?:ssh|telnet|api(?:-ssl)?|web(?:fig)?|rest|tcp-msg\([^)]+\)|romon-msg):(?<user>.+)@[^@\s/]+(?:/[^@\s]+)?\z}i
      UPTIME = /\A(?:(?<weeks>\d+)w)?(?:(?<days>\d+)d)?(?:(?<hours>\d+)h)?(?:(?<minutes>\d+)m)?(?:(?<seconds>\d+)s)?\z/
      CLOCK = /(?<hours>\d{1,2}):(?<minutes>\d{2}):(?<seconds>\d{2})(?:\.\d+)?\z/

      SCHEMA = <<~SQL # rubocop:disable Rails/SquishedSQLHeredocs -- No Active Support in the web runtime.
        CREATE TABLE IF NOT EXISTS routeros_polls (
          device TEXT PRIMARY KEY, collected_at INTEGER NOT NULL,
          uptime INTEGER NOT NULL, boot INTEGER NOT NULL, boot_at INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS routeros_events (
          id INTEGER PRIMARY KEY, device TEXT NOT NULL, boot INTEGER NOT NULL,
          fingerprint TEXT NOT NULL, router_time TEXT NOT NULL, actor TEXT NOT NULL,
          action TEXT NOT NULL, collected_at INTEGER NOT NULL,
          UNIQUE (device, boot, fingerprint)
        );
        CREATE INDEX IF NOT EXISTS routeros_events_history ON routeros_events (device, id);
      SQL

      class InvalidSnapshot < StandardError; end

      def initialize(path = File.join(Oxidized::Config::ROOT, 'web-routeros-audit.sqlite3'))
        @path = path
      end

      def record(device, output, collected_at: Time.now.to_i)
        uptime, events = parse_snapshot(output)
        File.open(@path, File::WRONLY | File::CREAT, 0o600) { |file| file.chmod(0o600) }
        with_database do |db|
          db.execute_batch(SCHEMA)
          db.transaction(:immediate) do
            previous = db.get_first_row('SELECT * FROM routeros_polls WHERE device = ?', [device])
            boot, boot_at = boot_for(db, device, previous, collected_at, uptime, events)
            events.each do |event|
              db.execute(<<~SQL, [device, boot, *event, collected_at]) # rubocop:disable Rails/SquishedSQLHeredocs
                INSERT INTO routeros_events (device, boot, fingerprint, router_time, actor, action, collected_at)
                VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT (device, boot, fingerprint) DO NOTHING
              SQL
            end
            db.execute(<<~SQL, [device, collected_at, uptime, boot, boot_at]) # rubocop:disable Rails/SquishedSQLHeredocs
              INSERT INTO routeros_polls (device, collected_at, uptime, boot, boot_at) VALUES (?, ?, ?, ?, ?)
              ON CONFLICT (device) DO UPDATE SET collected_at = excluded.collected_at, uptime = excluded.uptime,
                boot = excluded.boot, boot_at = excluded.boot_at
            SQL
          end
        end
      end

      def history(device, before: nil)
        return unless File.file?(@path)

        before = Integer(before.to_s, exception: false)
        before = nil unless before&.between?(1, (2**63) - 1)
        with_database(readonly: true) do |db|
          poll = db.get_first_row('SELECT collected_at FROM routeros_polls WHERE device = ?', [device])
          return unless poll

          events = db.execute(<<~SQL, [device, before, before, PAGE_SIZE + 1]) # rubocop:disable Rails/SquishedSQLHeredocs
            SELECT id, router_time, actor, action, collected_at FROM routeros_events
            WHERE device = ? AND (? IS NULL OR id < ?) ORDER BY id DESC LIMIT ?
          SQL
          older = events.length > PAGE_SIZE
          events.pop if older
          { collected_at: poll['collected_at'], events: events, next_before: older ? events.last['id'] : nil }
        end
      end

      private

      def with_database(**options)
        db = SQLite3::Database.new(@path, **options)
        db.results_as_hash = true
        db.busy_timeout = 1000
        yield db
      ensure
        db&.close
      end

      def boot_for(db, device, previous, collected_at, uptime, events) # rubocop:disable Metrics/ParameterLists
        boot_at = collected_at - uptime
        return [1, boot_at] unless previous

        boot = previous['boot']
        return [boot + 1, boot_at] if uptime < previous['uptime']
        return [boot, previous['boot_at']] if boot_at <= previous['boot_at'] + 60

        # A reboot can occur between polls even when the new uptime exceeds the old one.
        # If retained records overlap, the wall clock moved instead.
        overlap = events.any? do |fingerprint, *|
          db.get_first_value('SELECT 1 FROM routeros_events WHERE device = ? AND boot = ? AND fingerprint = ?', [device, boot, fingerprint])
        end
        [overlap ? boot : boot + 1, boot_at]
      end

      def parse_snapshot(output)
        lines = output.to_s.dup.force_encoding(Encoding::UTF_8).scrub.lines.map(&:strip)
        start = lines.index { |line| line.start_with?(HEADER) }
        finish = lines.index(FOOTER)
        raise InvalidSnapshot unless start && finish && finish > start

        uptime = duration_seconds(lines[start].delete_prefix(HEADER))
        raise InvalidSnapshot unless uptime

        [uptime, lines[(start + 1)...finish].filter_map { |line| parse_event(line) }]
      end

      def duration_seconds(value)
        clock = CLOCK.match(value)
        units = UPTIME.match(clock ? value[0...clock.begin(0)] : value)
        return if value.empty? || !units

        days = (units[:weeks].to_i * 7) + units[:days].to_i
        time = clock || units
        hours = (days * 24) + time[:hours].to_i
        minutes = (hours * 60) + time[:minutes].to_i
        (minutes * 60) + time[:seconds].to_i
      end

      def parse_event(line)
        entry = ENTRY.match(line)
        return unless entry

        clock = CLOCK.match(entry[:time])
        change = CHANGE.match(entry[:message].sub(COMMAND_SUFFIX, ''))
        return unless clock && change

        actor = change[:actor].to_s.strip.delete_prefix('"').delete_suffix('"')
        session = SESSION_ACTOR.match(actor.sub(PROXIED_SESSION, 'romon-msg:'))
        actor = session[:user] if session
        fingerprint = Digest::SHA256.hexdigest([entry[:id], clock[0], entry[:message]].join("\0"))
        [fingerprint, entry[:time], actor.empty? ? 'Unknown' : actor, change[:action]]
      end
    end
  end
end
