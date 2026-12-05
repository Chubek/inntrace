# frozen_string_literal: true

# Pure-Ruby helpers for the InnTRACE desktop GUI.
#
# This file deliberately does not require glimmer-dsl-libui or libui: it is
# loaded by headless tests and by the GUI views.  It contains:
#
# * ReportRequest - validation and argument construction for the existing
#   `query`, `nightly`, `history`, `changes`, and `observations` commands.
#   Keeping the argument builders here makes them testable without a display
#   and prevents the views from ever building shell strings.
# * ReportExport - CSV export with an atomic, permission-preserving write, and
#   plain-TeX generation/compilation using the repository's TeX82 engine.
#
# The GUI never formats a shell command.  Backend#run/#async receives an
# argument array; the methods below return argument arrays with each token
# already validated as a separate element.

require 'csv'
require 'date'
require 'json'
require 'open3'
require 'securerandom'
require 'tmpdir'

module InnTRACE
  module GUI
    # Validation and argument construction shared by the rate and history tabs.
    module ReportRequest
      DATE_PATTERN = /\A\d{4}-\d{2}-\d{2}\z/
      MAX_PROPERTY_BYTES = 256

      module_function

      # Parse one inclusive ISO calendar date.  Reports accept exactly
      # YYYY-MM-DD; accepting looser formats would make it too easy to send a
      # different day to the CLI than the one shown in the GUI.
      def parse_date(value, field: 'Date')
        text = value.to_s.strip
        unless DATE_PATTERN.match?(text)
          raise ArgumentError, "#{field} must be a date in YYYY-MM-DD form"
        end

        begin
          Date.iso8601(text)
        rescue Date::Error
          raise ArgumentError, "#{field} is not a real calendar date"
        end
      end

      # Validate an inclusive arrival range (FROM and THROUGH are both used by
      # query/nightly).  Returns [Date, Date].
      def date_range(from, through, from_field: 'Arrival from', through_field: 'Arrival through')
        start = parse_date(from, field: from_field)
        finish = parse_date(through, field: through_field)
        if finish < start
          raise ArgumentError, "#{through_field} must be on or after #{from_field.downcase}"
        end

        [start, finish]
      end

      def integer_in_range(value, range, label)
        number = begin
          Integer(value.to_s, 10)
        rescue ArgumentError, TypeError
          nil
        end
        unless number && range.cover?(number)
          raise ArgumentError, "#{label} must be an integer from #{range.begin} to #{range.end}"
        end

        number
      end

      def guests(value)
        integer_in_range(value, 1..50, 'Adults')
      end

      def nights(value)
        integer_in_range(value, 1..90, 'Nights')
      end

      # Accept either an array (from a multi-select widget) or the comma
      # separated text used by the compact rate selector.  Empty entries are
      # ignored, order is preserved, and duplicates are removed.
      def properties(value)
        list = value.is_a?(Array) ? value : value.to_s.split(',')
        keys = list.map { |item| item.to_s.strip }.reject(&:empty?)
        raise ArgumentError, 'Select at least one property key' if keys.empty?

        keys.each do |key|
          if key.bytesize > MAX_PROPERTY_BYTES || key.include?("\0")
            raise ArgumentError,
                  "Property keys must be at most #{MAX_PROPERTY_BYTES} bytes and contain no NUL"
          end
        end
        keys.uniq
      end

      def property(value)
        properties([value]).first
      end

      # Argument arrays for Backend#request(key, command, *args).  Numeric
      # values are rendered as decimal strings because Backend passes argv to
      # Process.spawn/Open3 without a shell.
      def query_arguments(from, through, guests_value, nights_value, property_list)
        start, finish = date_range(from, through)
        adult_count = guests(guests_value)
        night_count = nights(nights_value)
        keys = properties(property_list)
        [start.iso8601, finish.iso8601, adult_count.to_s, night_count.to_s, *keys]
      end

      def nightly_arguments(from, through, guests_value, property_list)
        start, finish = date_range(from, through)
        adult_count = guests(guests_value)
        keys = properties(property_list)
        [start.iso8601, finish.iso8601, adult_count.to_s, *keys]
      end

      def history_arguments(property_value, arrival, guests_value, nights_value)
        key = property(property_value)
        day = parse_date(arrival, field: 'Arrival')
        adult_count = guests(guests_value)
        night_count = nights(nights_value)
        [key, day.iso8601, adult_count.to_s, night_count.to_s]
      end

      def observations_arguments(property_value, arrival, guests_value, nights_value)
        history_arguments(property_value, arrival, guests_value, nights_value)
      end

      def changes_arguments(property_value, arrival, guests_value, nights_value)
        history_arguments(property_value, arrival, guests_value, nights_value)
      end

      # Generic row accessor used by the views.  Reports may be parsed from
      # JSON with string keys, while tests and future callers often use symbol
      # keys.  Never raise on an unexpected row shape.
      def row_value(row, key)
        return nil unless row.respond_to?(:[])

        if row.respond_to?(:key?)
          return row[key] if row.key?(key)
          string_key = key.to_s
          return row[string_key] if row.key?(string_key)
          symbol_key = string_key.to_sym
          return row[symbol_key] if row.key?(symbol_key)
        end

        row[key]
      rescue StandardError
        nil
      end

      # Normalised stream records from app.streams.  The exact row shape is
      # owned by Backend, so accept string or symbol keys and an optional
      # policy JSON string containing currency.
      def stream_rows(rows)
        Array(rows).filter_map do |row|
          next unless row.respond_to?(:[])

          provider = row_value(row, 'provider').to_s
          profile = row_value(row, 'profile_id') || row_value(row, 'profile')
          profile = profile.to_s
          next if provider.empty? && profile.empty?

          currency = row_value(row, 'currency')
          currency ||= policy_currency(row_value(row, 'policy'))
          {
            'provider' => provider.empty? ? nil : provider,
            'profile' => profile.empty? ? nil : profile,
            'currency' => currency&.to_s&.upcase,
            'label' => stream_label(provider, profile)
          }
        end
      end

      def policy_currency(policy)
        return policy['currency'] || policy[:currency] if policy.is_a?(Hash)
        return nil unless policy.is_a?(String) && !policy.strip.empty?

        parsed = JSON.parse(policy)
        parsed['currency'] if parsed.is_a?(Hash)
      rescue JSON::ParserError, TypeError
        nil
      end

      def stream_label(provider, profile)
        [provider, profile].compact.reject(&:empty?).join(' / ')
      end

      def provider_options(rows)
        stream_rows(rows).map { |row| row['provider'] }.compact.uniq.sort
      end

      def profile_options(rows, provider = nil)
        streams = stream_rows(rows)
        streams = streams.select { |row| row['provider'].to_s == provider.to_s } if provider
        streams.map { |row| row['profile'] }.compact.uniq.sort
      end

      def currency_for(rows, provider = nil, profile = nil)
        streams = stream_rows(rows)
        if provider || profile
          streams = streams.select do |row|
            (provider.nil? || row['provider'].to_s == provider.to_s) &&
              (profile.nil? || row['profile'].to_s == profile.to_s)
          end
        end
        streams.map { |row| row['currency'] }.compact.uniq.first
      end
    end

    # CSV and TeX export.  All file writes use a same-directory temporary file,
    # fsync, chmod, and rename so a crash cannot leave a truncated report.
    module ReportExport
      class TeXError < StandardError; end

      CSV_MODE = 0o644
      MAX_TEX_LINES = 520
      MAX_TEX_LINE_WIDTH = 76
      MAX_ESCAPED_CHUNK = 38
      MAX_DVI_BYTES = 2 * 1024 * 1024
      TRUNCATION_NOTICE = '[Report truncated; narrow the query or export fewer rows.]'

      # Plain-TeX active/special characters.  Escaping every one as \charNN{}
      # means generated data can never be interpreted as TeX commands.
      TEX_ESCAPES = begin
        escapes = '\\{}$&#^_%~'.chars.to_h { |char| [char, "\\char#{char.ord}{}"] }
        escapes[' '] = '\\ '
        escapes.freeze
      end

      module_function

      # ------------------------------------------------------------------
      # CSV
      # ------------------------------------------------------------------

      # Return a complete CSV document, headers first, followed by exactly the
      # supplied rows.  Values are converted to text; nil becomes an empty cell.
      def csv_string(headers, rows)
        header_values = Array(headers).map(&:to_s)
        CSV.generate(write_headers: true, headers: header_values, force_quotes: false) do |csv|
          Array(rows).each do |row|
            csv << csv_row_values(row, header_values)
          end
        end
      end

      def write_csv(path, headers, rows, mode: nil)
        atomic_write(path, csv_string(headers, rows), mode: mode)
      end

      def csv_row_values(row, headers)
        values = if row.is_a?(Hash)
                   headers.map do |header|
                     if row.key?(header)
                       row[header]
                     elsif row.key?(header.to_sym)
                       row[header.to_sym]
                     end
                   end
                 else
                   Array(row)
                 end
        values.map { |value| csv_value(value) }
      end

      def csv_value(value)
        case value
        when nil
          ''
        when Date, Time
          value.iso8601
        when true
          'true'
        when false
          'false'
        else
          value.to_s
        end
      end

      # ------------------------------------------------------------------
      # Atomic files
      # ------------------------------------------------------------------

      # Write content atomically.  If path already exists, its permission bits
      # are preserved.  The temporary file is always created in the target
      # directory so File.rename stays on one filesystem.
      def atomic_write(path, content, mode: nil)
        target = File.expand_path(path.to_s)
        directory = File.dirname(target)
        unless File.directory?(directory)
          raise ArgumentError, "Export directory does not exist: #{directory}"
        end
        if File.exist?(target) && File.directory?(target)
          raise ArgumentError, "Export path is a directory: #{target}"
        end

        existing_mode = existing_permissions(target)
        write_mode = mode || existing_mode || CSV_MODE
        temporary = File.join(
          directory,
          ".#{File.basename(target)}.#{Process.pid}.#{SecureRandom.hex(6)}.tmp"
        )

        begin
          File.open(temporary, File::WRONLY | File::CREAT | File::EXCL, write_mode) do |file|
            file.binmode
            file.write(content)
            file.flush
            file.fsync
          end
          File.chmod(write_mode, temporary)
          File.rename(temporary, target)
          fsync_directory(directory)
        ensure
          begin
            File.unlink(temporary) if File.exist?(temporary)
          rescue StandardError
            # Best effort; the rename either happened or the temp is harmless.
          end
        end
        target
      end

      def existing_permissions(path)
        return nil unless File.exist?(path)

        File.stat(path).mode & 0o7777
      rescue StandardError
        nil
      end

      def fsync_directory(directory)
        handle = File.open(directory, File::RDONLY)
        begin
          handle.fsync
        ensure
          handle.close
        end
      rescue StandardError
        # Directory fsync is unavailable on some filesystems/platforms.  The
        # file itself was already synced and renamed.
        nil
      end

      # ------------------------------------------------------------------
      # Plain TeX
      # ------------------------------------------------------------------

      # Escape one logical line and split it into TeX82-safe physical lines.
      # TeX82's input buffer holds about 500 bytes per physical line, so the
      # repository's MCP implementation wraps at 38 escaped characters and
      # joins the physical lines with a TeX comment.
      def tex_escape_line(line)
        text = line.to_s.gsub('€', 'EUR ').gsub('£', 'GBP ').gsub('¥', 'JPY ')
        ascii = text.encode('ASCII', invalid: :replace, undef: :replace, replace: '?')
        ascii = ascii.delete("\r\n")
        escaped = ascii.each_char.map { |char| TEX_ESCAPES.fetch(char, char) }
        escaped.each_slice(MAX_ESCAPED_CHUNK).map(&:join).join("%\n")
      end

      # Chunk a line to the report width before escaping.  This mirrors the
      # bounded plain-text generation in lib/inntrace_mcp.py without importing
      # Python or making TeX a runtime dependency.
      def wrap_line(line, width = MAX_TEX_LINE_WIDTH)
        text = line.to_s
        return [''] if text.empty?

        text.scan(/.{1,#{Integer(width)}}/m)
      end

      def tex_table_lines(headers, rows)
        header_values = Array(headers).map(&:to_s)
        lines = [header_values.join(' | ')]
        lines << ('-' * [header_values.join(' | ').length, 3].max)
        Array(rows).each do |row|
          values = csv_row_values(row, header_values)
          lines << values.join(' | ')
        end
        lines
      end

      # Generate a complete plain-TeX report.  `data` may be a String,
      # an Array/Hash of report rows, or already formatted text lines.
      def tex_source(title, data = nil, headers: nil, rows: nil, max_lines: MAX_TEX_LINES)
        content_lines = if headers
                          tex_table_lines(headers, rows || data)
                        elsif data.is_a?(String)
                          data.split(/\r?\n/, -1)
                        elsif data.is_a?(Array) && data.all? { |line| line.is_a?(String) }
                          data
                        elsif data.is_a?(Array)
                          JSON.pretty_generate(data).split(/\r?\n/)
                        elsif data.nil?
                          ['']
                        else
                          JSON.pretty_generate(data).split(/\r?\n/)
                        end

        lines = ["InnTRACE report: #{title}", '']
        truncated = false
        content_lines.each do |line|
          wrap_line(line).each do |wrapped|
            if lines.length >= max_lines - 1
              truncated = true
              break
            end
            lines << wrapped
          end
          break if truncated
        end
        lines << TRUNCATION_NOTICE if truncated
        lines = lines.first(max_lines)

        pages = []
        lines.each_slice(48) do |page_lines|
          page = page_lines.map { |line| "\\hbox{{\\strutbox #{tex_escape_line(line)}}}" }.join("\n")
          pages << "\\shipout\\vbox{{\n#{page}\n}}"
        end
        PREAMBLE + pages.join("\n") + "\n\\end\n"
      end

      def tex_source_from_rows(title, headers, rows, max_lines: MAX_TEX_LINES)
        tex_source(title, rows, headers: headers, rows: rows, max_lines: max_lines)
      end

      PREAMBLE = <<~'TEX'
        \catcode123=1
        \catcode125=2
        \catcode37=14
        \font\reportfont=cmtt10
        \reportfont
        \def\strutbox{\vrule height8pt depth3pt width0pt }
      TEX

      # ------------------------------------------------------------------
      # TeX82 engine and fonts
      # ------------------------------------------------------------------

      # Locate bin/tex82 in the repository/installed root, then an explicit
      # environment override, then PATH.  The returned path is always an
      # absolute executable file or nil.
      def find_tex_engine(root: nil, env: ENV)
        candidates = []
        override = env['INNTRACE_TEX_ENGINE']
        candidates << override if override && !override.to_s.strip.empty?
        candidates << File.join(root.to_s, 'bin', 'tex82') if root && !root.to_s.empty?
        candidates << File.expand_path('../../bin/tex82', __dir__)
        candidates.concat(path_candidates('tex82', env))

        candidates.map { |candidate| File.expand_path(candidate.to_s) }
                  .find { |candidate| File.file?(candidate) && File.executable?(candidate) }
      end

      def path_candidates(name, env)
        env.fetch('PATH', '').split(File::PATH_SEPARATOR).filter_map do |directory|
          next if directory.nil? || directory.empty?

          File.join(directory, name)
        end
      end

      # Locate cmtt10.tfm.  An explicit INNTRACE_TEX_FONTS wins, then the
      # ordinary kpsewhich lookup used by the existing Python MCP server.
      def find_tex_fonts(env: ENV, root: nil)
        explicit = env['INNTRACE_TEX_FONTS']
        if explicit && !explicit.to_s.strip.empty? &&
           File.file?(File.join(explicit.to_s, 'cmtt10.tfm'))
          return File.expand_path(explicit.to_s)
        end
        bundled = bundled_tex_data_dir(root)
        return bundled if bundled

        begin
          stdout, _stderr, status = Open3.capture3('kpsewhich', 'cmtt10.tfm')
        rescue Errno::ENOENT, StandardError
          return nil
        end
        return nil unless status.success?

        path = stdout.strip
        return nil if path.empty? || !File.file?(path)

        File.dirname(path)
      end

      def bundled_tex_data_dir(root = nil)
        directory = root && !root.to_s.empty? ? File.join(root.to_s, 'bin', 'data') :
                                                  File.expand_path('../../bin/data', __dir__)
        File.directory?(directory) && File.file?(File.join(directory, 'cmtt10.tfm')) ? directory : nil
      end

      def engine_status(root: nil, env: ENV)
        engine = find_tex_engine(root: root, env: env)
        fonts = find_tex_fonts(env: env, root: root)
        errors = []
        errors << 'Build bin/TeX82.c into bin/tex82 or set INNTRACE_TEX_ENGINE' unless engine
        errors << 'Set INNTRACE_TEX_FONTS to the directory containing cmtt10.tfm' unless fonts
        { engine: engine, fonts: fonts, ready: errors.empty?, errors: errors }
      end

      # Compile a generated source to DVI inside a caller-owned directory.
      # Environment values and argv are separate strings; no shell is used.
      def compile_dvi(source, directory:, engine:, fonts:, data_dir: nil, timeout: 20)
        unless engine && File.file?(engine) && File.executable?(engine)
          raise TeXError, 'TeX82 engine not found or not executable'
        end
        unless fonts && File.file?(File.join(fonts, 'cmtt10.tfm'))
          raise TeXError, 'cmtt10.tfm not found; set INNTRACE_TEX_FONTS'
        end
        data_dir = nil unless data_dir && File.directory?(data_dir)

        path = File.join(directory, 'report.tex')
        File.binwrite(path, source.encode('ASCII', invalid: :replace, undef: :replace, replace: '?'))
        font_paths = [fonts.to_s]
        input_paths = [directory.to_s]
        format_paths = []
        if data_dir
          font_paths << data_dir
          input_paths << data_dir
          format_paths << data_dir
        end
        format_paths << directory.to_s
        environment = {
          'TEXFONTS' => font_paths.uniq.join(':'),
          'TEXINPUTS' => input_paths.uniq.join(':'),
          'TEXFORMATS' => format_paths.uniq.join(':')
        }
        _stdout, stderr, status = run_engine(engine.to_s, directory.to_s, environment, timeout)
        unless status&.success?
          detail = stderr.to_s.strip
          detail = 'no diagnostic output' if detail.empty?
          raise TeXError, "TeX82 failed: #{detail}"
        end

        dvi_path = File.join(directory, 'report.dvi')
        unless File.file?(dvi_path)
          raise TeXError, 'TeX82 did not produce report.dvi'
        end
        data = File.binread(dvi_path, MAX_DVI_BYTES + 1)
        if data.bytesize > MAX_DVI_BYTES
          raise TeXError, 'TeX82 output exceeded 2 MiB'
        end

        data
      end

      def run_engine(engine, directory, environment, timeout)
        Open3.popen3(environment, engine, 'report.tex', chdir: directory) do |stdin, stdout, stderr, wait_thread|
          begin
            stdin.close
          rescue StandardError
            nil
          end
          out_reader = Thread.new { read_bounded(stdout, 256 * 1024) }
          err_reader = Thread.new { read_bounded(stderr, 256 * 1024) }
          unless wait_thread.join(timeout)
            terminate(wait_thread.pid)
            raise TeXError, "TeX82 timed out after #{timeout} seconds"
          end
          [out_reader.value, err_reader.value, wait_thread.value]
        end
      rescue Errno::ENOENT, Errno::EACCES => error
        raise TeXError, "Could not run TeX82: #{error.message}"
      end

      def read_bounded(io, limit)
        data = +''
        while (chunk = io.read(8192))
          data << chunk
          break if data.bytesize >= limit
        end
        data.byteslice(0, limit)
      ensure
        begin
          io.close
        rescue StandardError
          nil
        end
      end

      def terminate(pid)
        Process.kill('TERM', pid)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.0
        sleep(0.01) while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        Process.kill('KILL', pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      rescue StandardError
        nil
      end
      private_class_method :terminate

      # Export source to .tex and, optionally, a sibling .dvi.  A missing
      # engine or font directory raises TeXError *after* the .tex is safely
      # written, so the user still gets the source and an actionable message.
      def export_tex(path, source, compile_dvi: false, root: nil, env: ENV,
                     engine: nil, fonts: nil, timeout: 20)
        tex_path = atomic_write(path, source)
        return { tex: tex_path, dvi: nil, engine: nil, fonts: nil } unless compile_dvi

        engine ||= find_tex_engine(root: root, env: env)
        fonts ||= find_tex_fonts(env: env, root: root)
        data_dir = bundled_tex_data_dir(root)
        unless engine && File.file?(engine) && File.executable?(engine)
          raise TeXError,
                "TeX source saved to #{tex_path}, but bin/tex82 was not found or is not executable. " \
                'Build bin/TeX82.c or set INNTRACE_TEX_ENGINE.'
        end
        unless fonts && File.file?(File.join(fonts, 'cmtt10.tfm'))
          raise TeXError,
                "TeX source saved to #{tex_path}, but cmtt10.tfm was not found. " \
                'Set INNTRACE_TEX_FONTS to the TeX font directory.'
        end

        dvi_data = Dir.mktmpdir('inntrace-tex-') do |directory|
          compile_dvi(source, directory: directory, engine: engine, fonts: fonts,
                      data_dir: data_dir, timeout: timeout)
        end
        dvi_path = if tex_path.match?(/\.tex\z/i)
                     tex_path.sub(/\.tex\z/i, '.dvi')
                   else
                     "#{tex_path}.dvi"
                   end
        atomic_write(dvi_path, dvi_data)
        { tex: tex_path, dvi: dvi_path, engine: engine, fonts: fonts }
      end
    end
  end
end
