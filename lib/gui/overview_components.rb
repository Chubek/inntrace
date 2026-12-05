# Pure-Ruby presentation helpers for the Overview dashboard.
#
# This file deliberately does not require Glimmer or LibUI so it can be loaded
# and tested on a headless machine. The view is responsible for turning these
# normalised values into widgets.
require 'json'

module InnTRACE
  module GUI
    module OverviewData
      COVERAGE_DIMENSIONS = %w[stream property arrival occupancy stay_length].freeze
      WORKER_SLOTS = (1..8).to_a.freeze
      HEARTBEAT_STALE_SECONDS = 10
      EXPECTED_SCHEMA_VERSION = 3
      MISSING = 'n/a'.freeze

      NON_ADDITIVE_WARNING =
        'Coverage buckets are not additive: one itinerary appears in the stream total and in ' \
        'each property, arrival, occupancy and stay-length breakdown. Compare within one ' \
        'dimension; never sum across dimensions.'

      module_function

      # ---------------------------------------------------------------------
      # Formatting
      # ---------------------------------------------------------------------

      def number(value)
        return nil if value.nil? || value.to_s.strip.empty?
        return value.to_f if value.is_a?(Float)
        Float(value)
      rescue ArgumentError, TypeError
        nil
      end

      def integer(value)
        number = number(value)
        return nil if number.nil? || !number.finite?
        integer = number.to_i
        integer == number ? integer : nil
      rescue FloatDomainError
        nil
      end

      def format_count(value)
        number = number(value)
        return MISSING if number.nil?
        return format('%.2f', number) unless number == number.to_i

        digits = number.to_i.to_s
        sign = digits.start_with?('-') ? '-' : ''
        digits = digits.delete_prefix('-')
        "#{sign}#{digits.reverse.scan(/\d{1,3}/).join(',').reverse}"
      end

      def format_rate(value)
        number = number(value)
        return MISSING if number.nil?
        return format_count(number) if number == number.to_i

        format('%.2f', number)
      end

      def format_percent(part, total, precision: 1)
        part = number(part) || 0
        total = number(total) || 0
        return format("%.#{precision}f%%", 0.0) if total <= 0

        format("%.#{precision}f%%", (part.to_f / total) * 100.0)
      end

      def format_utc(value, fallback: 'not recorded')
        seconds = integer(value)
        return fallback if seconds.nil?

        Time.at(seconds).utc.strftime('%Y-%m-%d %H:%M:%S UTC')
      rescue ArgumentError, RangeError
        fallback
      end

      def format_age(seconds, fallback: 'unknown')
        value = number(seconds)
        return fallback if value.nil?

        value = value.round
        return 'just now' if value <= 0
        return "#{value}s" if value < 60

        minutes, remainder = value.divmod(60)
        return "#{minutes}m #{remainder}s" if minutes < 60

        hours, minutes = minutes.divmod(60)
        return "#{hours}h #{minutes}m" if hours < 24

        days, hours = hours.divmod(24)
        "#{days}d #{hours}h"
      end

      def format_duration(seconds)
        value = number(seconds)
        return 'in flight' if value.nil?

        value = value.round
        return '0s' if value <= 0

        format_age(value)
      end

      def parse_json_object(value)
        return value if value.is_a?(Hash)
        return {} unless value.is_a?(String) && !value.empty?

        parsed = JSON.parse(value)
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError
        {}
      end

      # ---------------------------------------------------------------------
      # Coverage
      # ---------------------------------------------------------------------

      def array_of_hashes(value)
        return [] unless value.is_a?(Array)

        value.select { |row| row.is_a?(Hash) }
      end

      def coverage_summary(status_data)
        rows = array_of_hashes(status_data.is_a?(Hash) ? status_data['coverage'] : nil)
        # The "stream" dimension contains one row per provider/profile and is the
        # only additive total. The other dimensions intentionally overlap it.
        streams = rows.select { |row| row['dimension'].to_s == 'stream' }

        planned = sum_field(streams, 'planned')
        observed = sum_field(streams, 'observed')
        last_observed_at = streams.filter_map { |row| integer(row['last_observed_at']) }.max

        percent = planned.positive? ? (observed.to_f / planned) * 100.0 : 0.0
        {
          streams: streams.map { |row| stream_name(row) }.reject(&:empty?).uniq,
          planned: planned,
          observed: observed,
          stale: sum_field(streams, 'stale'),
          unseen: sum_field(streams, 'unseen'),
          failed: sum_field(streams, 'failed'),
          unsupported: sum_field(streams, 'unsupported'),
          available: sum_field(streams, 'available'),
          unavailable: sum_field(streams, 'unavailable'),
          queued: sum_field(streams, 'queued'),
          leased: sum_field(streams, 'leased'),
          last_observed_at: last_observed_at,
          coverage_percent: percent
        }
      end

      def coverage_progress(status_data)
        percent = coverage_summary(status_data)[:coverage_percent]
        [[percent, 0.0].max, 100.0].min
      end

      def coverage_buckets(status_data)
        rows = array_of_hashes(status_data.is_a?(Hash) ? status_data['coverage'] : nil)
        rows.map do |row|
          dimension = row['dimension'].to_s
          planned = integer(row['planned']) || 0
          observed = integer(row['observed']) || 0
          {
            dimension: dimension,
            stream: stream_name(row),
            bucket: row['bucket'].nil? ? '' : row['bucket'].to_s,
            planned: planned,
            observed: observed,
            stale: integer(row['stale']) || 0,
            unseen: integer(row['unseen']) || 0,
            failed: integer(row['failed']) || 0,
            unsupported: integer(row['unsupported']) || 0,
            available: integer(row['available']) || 0,
            unavailable: integer(row['unavailable']) || 0,
            queued: integer(row['queued']) || 0,
            leased: integer(row['leased']) || 0,
            coverage_percent: planned.positive? ? (observed.to_f / planned) * 100.0 : 0.0,
            oldest_source_at: integer(row['oldest_source_at']),
            last_observed_at: integer(row['last_observed_at'])
          }
        end.sort_by do |bucket|
          [COVERAGE_DIMENSIONS.index(bucket[:dimension]) || COVERAGE_DIMENSIONS.size,
           bucket[:stream], bucket[:bucket]]
        end
      end

      def coverage_table_rows(status_data)
        coverage_buckets(status_data).map do |bucket|
          [
            bucket[:dimension],
            bucket[:stream],
            bucket[:bucket],
            format_count(bucket[:planned]),
            format_count(bucket[:observed]),
            format_percent(bucket[:observed], bucket[:planned]),
            format_count(bucket[:stale]),
            format_count(bucket[:failed]),
            format_count(bucket[:queued]),
            format_count(bucket[:leased])
          ]
        end
      end

      # ---------------------------------------------------------------------
      # Providers, quotas, circuit state and throughput
      # ---------------------------------------------------------------------

      def normalize_circuit(value, open_until: nil, failure_streak: nil, now: Time.now.to_i)
        text = value.to_s.downcase.tr('-', '_')
        return text if %w[closed half_open open].include?(text)

        open = integer(open_until) || 0
        streak = integer(failure_streak) || 0
        return 'open' if open > now
        return 'half_open' if streak.positive?

        'closed'
      end

      def quota_text(used, limit, exhausted: nil)
        exhausted = used.to_f >= limit.to_f if exhausted.nil? && !used.nil? && !limit.nil?
        limit_text = limit.nil? ? 'no limit' : format_count(limit)
        text = "#{format_count(used)} / #{limit_text}"
        text += " (#{format_percent(used, limit)})" unless limit.nil?
        text += ' EXHAUSTED' if exhausted
        text
      end

      def provider_rows(status_data, now: Time.now.to_i)
        providers = array_of_hashes(status_data.is_a?(Hash) ? status_data['providers'] : nil)
        attempts = array_of_hashes(status_data.is_a?(Hash) ? status_data['last_24h_attempts'] : nil)

        providers.map do |row|
          provider = row['provider'].to_s
          policy = parse_json_object(row['policy'])
          daily_limit = integer(policy['daily_requests'])
          monthly_limit = integer(policy['monthly_requests'])
          daily_used = integer(row['daily_used_current'])
          daily_used = integer(row['daily_used']) if daily_used.nil?
          monthly_used = integer(row['monthly_used_current'])
          monthly_used = integer(row['monthly_used']) if monthly_used.nil?

          daily_exhausted = !daily_used.nil? && !daily_limit.nil? && daily_used >= daily_limit
          monthly_exhausted = !monthly_used.nil? && !monthly_limit.nil? && monthly_used >= monthly_limit

          matching = attempts.select { |attempt| attempt['provider'].to_s == provider }
          requests = sum_field(matching, 'requests')
          successes = matching.select { |attempt| attempt['outcome'].to_s == 'success' }.sum { |attempt| integer(attempt['requests']) || 0 }
          partials = matching.select { |attempt| attempt['outcome'].to_s == 'partial' }.sum { |attempt| integer(attempt['requests']) || 0 }
          errors = matching.select { |attempt| attempt['outcome'].to_s == 'error' }.sum { |attempt| integer(attempt['requests']) || 0 }
          abandoned = matching.select { |attempt| attempt['outcome'].to_s == 'abandoned' }.sum { |attempt| integer(attempt['requests']) || 0 }
          deferred = matching.select { |attempt| attempt['failure'].to_s == 'deferred' }.sum { |attempt| integer(attempt['requests']) || 0 }
          observations = sum_field(matching, 'observations')
          mean_seconds = weighted_mean(matching, 'mean_seconds', 'requests')

          {
            provider: provider,
            daily_used: daily_used,
            daily_limit: daily_limit,
            daily_text: quota_text(daily_used, daily_limit, exhausted: daily_exhausted),
            daily_exhausted: daily_exhausted,
            monthly_used: monthly_used,
            monthly_limit: monthly_limit,
            monthly_text: quota_text(monthly_used, monthly_limit, exhausted: monthly_exhausted),
            monthly_exhausted: monthly_exhausted,
            circuit: normalize_circuit(row['circuit'], open_until: row['open_until'],
                                       failure_streak: row['failure_streak'], now: now),
            in_flight: integer(row['in_flight']) || 0,
            requests_24h: requests,
            success_24h: successes,
            partial_24h: partials,
            error_24h: errors,
            abandoned_24h: abandoned,
            deferred_24h: deferred,
            observations_24h: observations,
            mean_seconds_24h: mean_seconds,
            throughput_text: "#{format_count(requests)} req/24h " \
                             "(#{format_count(successes)} ok, #{format_count(errors)} failed, " \
                             "#{format_count(partials)} partial, #{format_count(abandoned)} abandoned)"
          }
        end
      end

      def provider_table_rows(status_data, now: Time.now.to_i)
        provider_rows(status_data, now: now).map do |row|
          [
            row[:provider],
            row[:daily_text],
            row[:monthly_text],
            row[:circuit],
            format_count(row[:in_flight]),
            row[:throughput_text]
          ]
        end
      end

      # ---------------------------------------------------------------------
      # Capacity estimates
      # ---------------------------------------------------------------------

      def capacity_summary(capacity_data)
        raw = capacity_data.is_a?(Hash) ? capacity_data : {}
        providers = array_of_hashes(raw['providers'] || raw['capacity'])
        worker_raw = raw['worker_pool'] || raw['worker_capacity']
        worker_raw = {} unless worker_raw.is_a?(Hash)

        provider_rows = providers.map do |row|
          target = number(row['target_requests_per_day'])
          sustainable = number(row['sustainable_requests_per_day_upper_bound'])
          shortfall = if target && sustainable
                        [target - sustainable, 0.0].max
                      end
          {
            provider: row['provider'].to_s,
            target_requests_per_day: target,
            sustainable_requests_per_day: sustainable,
            shortfall_requests_per_day: shortfall,
            exceeds: row['coverage_exceeds_capacity'] == true || (shortfall || 0).positive?,
            initial_requests: integer(row['initial_requests_best_case']),
            initial_days: integer(row['minimum_initial_days_at_sustainable_rate']),
            refresh_multiplier: number(row['minimum_refresh_interval_multiplier'])
          }
        end

        required = number(worker_raw['required_worker_seconds_per_day'])
        available = number(worker_raw['available_worker_seconds_per_day'])
        worker_shortfall = if required && available
                             [required - available, 0.0].max
                           end
        worker = {
          workers: integer(worker_raw['workers']) || WORKER_SLOTS.size,
          required_seconds_per_day: required,
          available_seconds_per_day: available,
          shortfall_seconds_per_day: worker_shortfall,
          exceeds: worker_raw['coverage_exceeds_capacity'] == true || (worker_shortfall || 0).positive?
        }

        {
          provider_rows: provider_rows,
          providers: provider_rows,
          worker_pool: worker,
          shortfall: provider_rows.any? { |row| row[:exceeds] } || worker[:exceeds]
        }
      end

      def capacity_table_rows(capacity_data)
        capacity_summary(capacity_data)[:provider_rows].map do |row|
          [
            row[:provider],
            format_rate(row[:target_requests_per_day]),
            format_rate(row[:sustainable_requests_per_day]),
            format_rate(row[:shortfall_requests_per_day]),
            format_count(row[:initial_requests]),
            format_count(row[:initial_days]),
            format_rate(row[:refresh_multiplier])
          ]
        end
      end

      def worker_capacity_text(summary_or_data)
        summary = if summary_or_data.is_a?(Hash) && summary_or_data.key?(:worker_pool)
                    summary_or_data
                  else
                    capacity_summary(summary_or_data)
                  end
        worker = summary[:worker_pool]
        if worker[:required_seconds_per_day].nil? || worker[:available_seconds_per_day].nil?
          return "Worker pool: #{format_count(worker[:workers])} workers; capacity estimate unavailable"
        end

        text = "Worker pool: #{format_count(worker[:workers])} workers; " \
               "required #{format_rate(worker[:required_seconds_per_day])} s/day; " \
               "available #{format_rate(worker[:available_seconds_per_day])} s/day"
        if worker[:exceeds]
          text += "; SHORTFALL #{format_rate(worker[:shortfall_seconds_per_day])} s/day"
        else
          text += '; within capacity'
        end
        text
      end

      # ---------------------------------------------------------------------
      # Eight worker slots
      # ---------------------------------------------------------------------

      def heartbeat_freshness(state, last_heartbeat, now: Time.now.to_i,
                              stale_seconds: HEARTBEAT_STALE_SECONDS)
        state = state.to_s
        return 'missing' if state.empty? || state == 'missing'
        return 'stopped' if state == 'stopped'

        heartbeat = integer(last_heartbeat)
        return 'never' if heartbeat.nil?

        age = (integer(now) || Time.now.to_i) - heartbeat
        age > stale_seconds ? 'stale' : 'fresh'
      end

      def worker_marker(state, freshness)
        state = state.to_s
        return 'MISSING' if state == 'missing'
        return 'STOPPED' if state == 'stopped'
        return 'NEVER STARTED' if freshness == 'never'
        return 'STALE' if freshness == 'stale'
        return 'BACKOFF' if state == 'backoff'

        freshness == 'fresh' ? 'FRESH' : 'UNKNOWN'
      end

      def worker_slots(status_data, now: Time.now.to_i, stale_seconds: HEARTBEAT_STALE_SECONDS)
        workers = array_of_hashes(status_data.is_a?(Hash) ? status_data['workers'] : nil)
        by_slot = {}
        workers.each do |row|
          slot = integer(row['slot'])
          by_slot[slot] = row if slot
        end
        has_run = status_data.is_a?(Hash) && status_data['run'].is_a?(Hash)

        WORKER_SLOTS.map do |slot|
          row = by_slot[slot]
          if row.nil?
            {
              slot: slot,
              present: false,
              state: 'missing',
              marker: has_run ? 'MISSING' : 'NEVER STARTED',
              worker_id: MISSING,
              pid: MISSING,
              last_heartbeat: nil,
              heartbeat_utc: 'never',
              heartbeat_age: nil,
              heartbeat_age_text: 'never',
              freshness: 'missing',
              restarts: nil
            }
          else
            state = row['state'].to_s.empty? ? 'unknown' : row['state'].to_s
            heartbeat = integer(row['last_heartbeat'])
            age = heartbeat.nil? ? nil : (now - heartbeat)
            freshness = heartbeat_freshness(state, heartbeat, now: now, stale_seconds: stale_seconds)
            {
              slot: slot,
              present: true,
              state: state,
              marker: worker_marker(state, freshness),
              worker_id: row['worker_id'].nil? ? MISSING : row['worker_id'].to_s,
              pid: row['pid'].nil? ? MISSING : row['pid'].to_s,
              last_heartbeat: heartbeat,
              heartbeat_utc: format_utc(heartbeat, fallback: 'never'),
              heartbeat_age: age,
              heartbeat_age_text: age.nil? ? 'never' : format_age(age),
              freshness: freshness,
              restarts: integer(row['restarts'])
            }
          end
        end
      end

      def worker_table_rows(status_data, now: Time.now.to_i)
        worker_slots(status_data, now: now).map do |slot|
          [
            slot[:slot].to_s,
            slot[:state],
            slot[:marker],
            slot[:worker_id],
            slot[:pid],
            slot[:heartbeat_utc],
            slot[:heartbeat_age_text],
            slot[:freshness],
            slot[:restarts].nil? ? MISSING : format_count(slot[:restarts])
          ]
        end
      end

      # ---------------------------------------------------------------------
      # Attempts and audit diagnostics
      # ---------------------------------------------------------------------

      def attempt_marker(outcome, failure = nil)
        case outcome.to_s
        when 'success' then 'OK'
        when 'partial' then 'PARTIAL'
        when 'error' then failure.to_s == 'deferred' ? 'DEFERRED' : 'FAILED'
        when 'abandoned' then 'ABANDONED'
        when '', 'in_flight' then 'IN FLIGHT'
        else outcome.to_s.upcase
        end
      end

      def attempt_rows(attempts_data)
        rows = if attempts_data.is_a?(Hash)
                 attempts_data['attempts'] || attempts_data['rows']
               else
                 attempts_data
               end
        rows = array_of_hashes(rows)
        rows.map do |row|
          reserved_at = integer(row['reserved_at'])
          finished_at = integer(row['finished_at'])
          started_at_ms = integer(row['started_at_ms'])
          duration = if finished_at && started_at_ms
                       finished_at - (started_at_ms / 1000.0)
                     elsif finished_at && reserved_at
                       finished_at - reserved_at
                     end
          outcome = row['outcome'].nil? ? 'in_flight' : row['outcome'].to_s
          {
            id: row['id'].to_s,
            run_id: row['run_id'],
            worker_id: row['worker_id'].to_s,
            provider: row['provider'].to_s,
            profile_id: row['profile_id'].to_s,
            kind: row['kind'].to_s,
            reserved_at: reserved_at,
            reserved_utc: format_utc(reserved_at),
            started_at_ms: started_at_ms,
            finished_at: finished_at,
            finished_utc: format_utc(finished_at, fallback: 'in flight'),
            outcome: outcome,
            marker: attempt_marker(outcome, row['failure']),
            failure: row['failure'].nil? ? MISSING : row['failure'].to_s,
            http_status: integer(row['http_status']),
            retry_after: integer(row['retry_after']),
            itinerary_count: integer(row['itinerary_count']) || 0,
            observation_count: integer(row['observation_count']) || 0,
            duration_seconds: duration,
            duration_text: duration.nil? ? 'in flight' : format_duration(duration)
          }
        end.sort_by { |row| [row[:reserved_at] || 0, row[:id]] }.reverse
      end

      def attempt_table_rows(attempts_data)
        attempt_rows(attempts_data).map do |row|
          [
            row[:reserved_utc],
            row[:provider],
            row[:profile_id],
            row[:kind],
            row[:marker],
            row[:failure],
            row[:http_status].nil? ? MISSING : row[:http_status].to_s,
            format_count(row[:itinerary_count]),
            format_count(row[:observation_count]),
            row[:duration_text],
            row[:worker_id].empty? ? MISSING : row[:worker_id]
          ]
        end
      end

      def audit_summary(audit_data)
        unless audit_data.is_a?(Hash) && !audit_data.empty?
          return {
            available: false,
            ok: false,
            status: 'Unavailable',
            issues: [],
            issue_count: 0,
            schema_version: nil,
            expected_schema_version: EXPECTED_SCHEMA_VERSION,
            schema_warning: nil,
            counts: {},
            guidance: 'Audit report unavailable. Confirm the database exists and is readable.'
          }
        end

        issues = Array(audit_data['issues']).map(&:to_s)
        ok = audit_data['ok'] == true && issues.empty?
        version = integer(audit_data['schema_version'])
        expected = integer(audit_data['expected_schema_version']) || EXPECTED_SCHEMA_VERSION
        schema_warning = if version.nil?
                           "Audit did not report a schema version; the current schema is #{expected}."
                         elsif version != expected
                           "Database schema is version #{version}; this build expects version #{expected}. " \
                             'Run `ruby inntrace.rb migrate` before collecting.'
                         end
        guidance = if !ok
                     'Audit found issues. Review the rows below and run `ruby inntrace.rb audit` for details.'
                   elsif schema_warning
                     schema_warning
                   end
        {
          available: true,
          ok: ok,
          status: ok ? 'OK - no issues' : "ISSUES - #{issues.size}",
          issues: issues,
          issue_count: issues.size,
          schema_version: version,
          expected_schema_version: expected,
          schema_warning: schema_warning,
          counts: audit_data['counts'].is_a?(Hash) ? audit_data['counts'] : {},
          guidance: guidance
        }
      end

      def audit_issue_rows(audit_data)
        summary = audit_summary(audit_data)
        rows = summary[:issues].map { |issue| ['issue', issue] }
        rows << ['warning', summary[:schema_warning]] if summary[:schema_warning]
        rows << ['unavailable', summary[:guidance]] if !summary[:available] && summary[:guidance]
        rows
      end

      # ---------------------------------------------------------------------
      # Run state and guidance
      # ---------------------------------------------------------------------

      def run_summary(status_data)
        run = status_data.is_a?(Hash) ? status_data['run'] : nil
        unless run.is_a?(Hash)
          return {
            present: false,
            running: false,
            state: 'no run',
            outcome: nil,
            started_at: nil,
            finished_at: nil,
            duration_seconds: nil,
            text: 'No ingestion run recorded'
          }
        end

        started_at = integer(run['started_at'])
        finished_at = integer(run['finished_at'])
        running = finished_at.nil?
        outcome = run['outcome'].nil? ? nil : run['outcome'].to_s
        state = running ? 'running' : (outcome || 'unknown')
        duration = finished_at && started_at ? finished_at - started_at : nil
        text = if running
                 "running since #{format_utc(started_at)}"
               elsif finished_at
                 "#{state} - finished #{format_utc(finished_at)}"
               else
                 state
               end
        {
          present: true,
          running: running,
          state: state,
          outcome: outcome,
          started_at: started_at,
          finished_at: finished_at,
          duration_seconds: duration,
          text: text
        }
      end

      def status_empty?(status_data)
        return true unless status_data.is_a?(Hash)

        array_of_hashes(status_data['coverage']).empty? &&
          array_of_hashes(status_data['workers']).empty? &&
          status_data['run'].nil?
      end

      def missing_database_guidance
        'Database not found. Run `ruby inntrace.rb plan` (or `migrate`) to create and plan it, ' \
          'or choose an existing database in Settings.'
      end

      def guidance(db_exists: true, status_data: nil, audit_data: nil, status_error: nil)
        messages = []
        unless db_exists
          messages << missing_database_guidance
          messages << 'The window can stay open; the overview will recover when the database appears.'
          return messages
        end

        unless status_error.nil? || status_error.to_s.empty?
          messages << "Status request failed: #{status_error}. Check the database path and collector state."
        end

        if status_data.is_a?(Hash) && status_empty?(status_data)
          messages << 'No survey jobs or worker history are recorded yet. Run `ruby inntrace.rb plan`, ' \
                      'then start the collector.'
        end

        if audit_data.is_a?(Hash) && !audit_data.empty?
          audit = audit_summary(audit_data)
          messages << audit[:schema_warning] if audit[:schema_warning]
          messages << audit[:guidance] if audit[:guidance] && !audit[:ok]
        end

        messages.compact.uniq
      end

      # ---------------------------------------------------------------------
      # Small internal helpers
      # ---------------------------------------------------------------------

      def stream_name(row)
        provider = row['provider'].to_s
        profile = row['profile_id'].to_s
        return provider if profile.empty?
        return profile if provider.empty?

        "#{provider}/#{profile}"
      end

      def sum_field(rows, field)
        rows.sum { |row| integer(row[field]) || 0 }
      end

      def weighted_mean(rows, value_field, weight_field)
        weighted = rows.sum do |row|
          value = number(row[value_field])
          weight = number(row[weight_field]) || 0
          value && weight.positive? ? value * weight : 0
        end
        total_weight = rows.sum do |row|
          weight = number(row[weight_field]) || 0
          weight.positive? ? weight : 0
        end
        return nil unless total_weight.positive?

        weighted / total_weight
      end
    end
  end
end
