# frozen_string_literal: true

require 'json'
require 'open3'

module InnTRACE
  module GUI
    # Read/control deployed services by reusing lib/inntrace_services.py.
    #
    # It never implements a second service manager and never invokes a shell.
    # Every Python invocation uses an argv array, a bounded timeout, bounded
    # output, and a JSON response.
    class ServiceControl
      SERVICES = %w[work browser competitors mcp proxy].freeze
      ACTIONS = %w[start stop restart].freeze
      DEFAULT_TIMEOUT = 20
      MAX_OUTPUT = 128 * 1024

      PYTHON_SCRIPT = <<~'PY'
        import json
        import os
        import signal
        import subprocess
        import sys

        root, request_json = sys.argv[1], sys.argv[2]
        sys.path.insert(0, os.path.join(root, "lib"))
        request = json.loads(request_json)

        def respond(value):
            print(json.dumps(value, sort_keys=True))
            raise SystemExit(0)

        def unavailable(reason):
            respond({"ok": True, "available": False, "reason": reason,
                     "init": None, "services": [], "errors": [reason]})

        def bounded(text, limit=32768):
            text = text or ""
            return text[-limit:]

        def terminate(proc, sig):
            try:
                os.killpg(proc.pid, sig)
            except OSError:
                try:
                    proc.kill()
                except OSError:
                    pass

        def run_command(argv, timeout):
            try:
                proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                        text=True, start_new_session=True)
            except OSError as exc:
                return {"command": argv, "exit_status": None, "output": "",
                        "error": str(exc), "timed_out": False}
            timed_out = False
            try:
                out, err = proc.communicate(timeout=timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
                terminate(proc, signal.SIGTERM)
                try:
                    out, err = proc.communicate(timeout=1)
                except subprocess.TimeoutExpired:
                    terminate(proc, signal.SIGKILL)
                    try:
                        out, err = proc.communicate(timeout=1)
                    except subprocess.TimeoutExpired:
                        out, err = "", ""
            return {"command": argv, "exit_status": proc.returncode,
                    "output": bounded(out), "error": bounded(err),
                    "timed_out": timed_out}

        try:
            import inntrace_services as services
        except Exception as exc:
            unavailable("Service helper unavailable: %s" % exc)

        if not os.environ.get("INNTRACE_DEPLOYMENT"):
            default = str(services.DEPLOYMENT_FILE)
            if os.path.exists(default):
                os.environ["INNTRACE_DEPLOYMENT"] = default
        try:
            deployment = services.load_deployment()
        except Exception as exc:
            unavailable("Deployment configuration is unreadable: %s" % exc)

        if not deployment or not deployment.get("init"):
            unavailable("No deployed service manager is configured on this host.")
        try:
            enabled = list(services.enabled_services(deployment))
        except Exception as exc:
            unavailable("Deployment configuration is invalid: %s" % exc)

        mode = request.get("mode")
        timeout = float(request.get("timeout", 3.0))
        timeout = max(0.5, min(timeout, 10.0))

        def status_entry(name):
            try:
                argv = services.service_command(deployment, name, "status")
            except Exception as exc:
                return {"name": name, "enabled": True, "running": False,
                        "exit_status": None, "command": [], "output": "",
                        "error": str(exc), "timed_out": False}
            result = run_command(argv, timeout)
            result.update({"name": name, "enabled": True,
                           "running": result.get("exit_status") == 0})
            return result

        if mode == "status":
            entries = [status_entry(name) for name in enabled]
            errors = [entry["error"] for entry in entries if entry.get("error")]
            respond({"ok": not errors, "available": True,
                     "init": deployment.get("init"), "services": entries,
                     "errors": errors})

        if mode != "action":
            respond({"ok": False, "available": True, "error": "Unknown service request",
                     "services": [], "errors": ["Unknown service request"]})

        service = request.get("service")
        action = request.get("action")
        if action not in services.ACTIONS:
            respond({"ok": False, "available": True,
                     "error": "Unsupported service action",
                     "services": [], "errors": ["Unsupported service action"]})
        if service not in enabled:
            respond({"ok": False, "available": True,
                     "error": "%s is not an enabled deployed service" % service,
                     "services": [], "errors": ["service not enabled"]})
        try:
            argv = services.service_command(deployment, service, action)
        except Exception as exc:
            respond({"ok": False, "available": True, "error": str(exc),
                     "services": [], "errors": [str(exc)]})
        result = run_command(argv, timeout)
        result.update({"name": service, "enabled": True, "action": action})
        error = None
        if result.get("timed_out"):
            error = "Service action timed out"
        elif result.get("exit_status") != 0:
            error = "Service action exited with status %s" % result.get("exit_status")
        respond({"ok": error is None, "available": True,
                 "init": deployment.get("init"), "services": [result],
                 "error": error, "errors": ([error] if error else [])})
      PY

      attr_reader :root, :python, :timeout, :services

      def initialize(root:, python: 'python3', env: ENV, timeout: DEFAULT_TIMEOUT,
                     runner: nil, max_output: MAX_OUTPUT)
        @root = File.expand_path(root.to_s)
        @python = python.to_s
        @env = env || ENV
        @timeout = Float(timeout)
        @timeout = DEFAULT_TIMEOUT unless @timeout.positive?
        @max_output = Integer(max_output)
        @runner = runner
        @last = nil
      end

      # Read-only status for every service enabled by the deployment.
      def status(timeout: nil)
        invoke('status', timeout: timeout)
      end

      def refresh(timeout: nil)
        status(timeout: timeout)
      end

      def available?(timeout: nil)
        status(timeout: timeout)['available'] == true
      end

      def last
        @last
      end

      # Deployed service actions require allow_write: true from an explicit
      # user click. They are never used to start a local collector.
      def action(service, verb, allow_write: false, timeout: nil)
        verb = verb.to_s
        service = service.to_s
        unless allow_write
          return failure('Explicit user action is required to control a deployed service.')
        end
        unless ACTIONS.include?(verb)
          return failure("Unsupported service action: #{verb}")
        end
        unless SERVICES.include?(service)
          return failure("Unsupported service: #{service}")
        end

        invoke('action', service: service, action: verb, timeout: timeout)
      end

      def invocation_argv(mode, service: nil, action: nil, timeout: nil)
        request = {
          'mode' => mode.to_s,
          'timeout' => [timeout || @timeout, 10.0].min
        }
        request['service'] = service.to_s if service
        request['action'] = action.to_s if action
        [@python, '-c', PYTHON_SCRIPT, @root, JSON.generate(request)]
      end

      private

      def invoke(mode, service: nil, action: nil, timeout: nil)
        argv = invocation_argv(mode, service: service, action: action, timeout: timeout)
        limit = timeout ? Float(timeout) : @timeout
        started = monotonic
        out, err, status, timed_out = run(argv, limit)
        duration = monotonic - started

        if timed_out || status.nil?
          return failure("Service helper timed out after #{limit.round(1)}s.", stderr: err,
                         duration: duration)
        end

        begin
          data = JSON.parse(out.to_s)
        rescue JSON::ParserError
          message = "Service helper returned invalid JSON (exit #{status})."
          message += " #{safe(err)}" unless safe(err).empty?
          return failure(message, stderr: err, exit_status: status, duration: duration)
        end
        unless data.is_a?(Hash)
          return failure('Service helper returned a non-object JSON response.', stderr: err,
                         exit_status: status, duration: duration)
        end

        data = normalize_keys(data)
        data['ok'] = data.key?('ok') ? !!data['ok'] : false
        data['available'] = !!data['available']
        data['services'] = [] unless data['services'].is_a?(Array)
        data['errors'] = [] unless data['errors'].is_a?(Array)
        data['exit_status'] = status if !data.key?('exit_status') || status != 0
        data['duration'] = duration
        data['stderr'] = safe(err)
        unless data['available']
          data['reason'] ||= data['error'] || 'Service management is unavailable on this host.'
          data['error'] ||= data['reason']
        end
        @last = data
        data
      rescue StandardError => error
        failure("Service helper failed: #{error.class}: #{error.message}", duration: monotonic - started)
      end

      def run(argv, timeout)
        result = if @runner
                   @runner.call(argv, timeout)
                 else
                   self.class.default_runner(argv, timeout, env: @env, max_output: @max_output)
                 end
        parts = Array(result)
        out, err, status, timed_out = parts
        status = status.exitstatus if status.respond_to?(:exitstatus)
        [safe(out), safe(err), status.nil? ? nil : Integer(status),
         timed_out == true || status.nil?]
      end

      def normalize_keys(value)
        value.each_with_object({}) do |(key, item), result|
          result[key.to_s] = if item.is_a?(Array)
                               item.map { |entry| entry.is_a?(Hash) ? normalize_keys(entry) : entry }
                             elsif item.is_a?(Hash)
                               normalize_keys(item)
                             else
                               item
                             end
        end
      end

      def failure(message, stderr: '', exit_status: nil, duration: nil)
        text = safe(message)
        data = {
          'ok' => false,
          'available' => false,
          'reason' => text,
          'error' => text,
          'services' => [],
          'errors' => [text],
          'stderr' => safe(stderr),
          'exit_status' => exit_status,
          'duration' => duration || 0.0
        }
        @last = data
        data
      end

      def safe(value)
        value.to_s.byteslice(0, @max_output).to_s.force_encoding(Encoding::UTF_8).scrub('')
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def self.default_runner(argv, timeout, env: ENV, max_output: MAX_OUTPUT)
        environment = ENV.to_h
        (env.respond_to?(:to_h) ? env.to_h : {}).each do |key, value|
          value.nil? ? environment.delete(key.to_s) : environment[key.to_s] = value.to_s
        end
        out = +''
        err = +''
        status = nil
        timed_out = false
        Open3.popen3(environment, *argv, pgroup: true) do |stdin, stdout, stderr, waiter|
          stdin.close
          readers = [
            Thread.new { read_bounded(stdout, max_output) },
            Thread.new { read_bounded(stderr, max_output) }
          ]
          if waiter.join(timeout)
            status = waiter.value
          else
            timed_out = true
            terminate_group(waiter.pid, 'TERM')
            if waiter.join(1)
              status = waiter.value
            else
              terminate_group(waiter.pid, 'KILL')
              status = waiter.join(1) ? waiter.value : nil
            end
          end
          out = readers[0].value
          err = readers[1].value
        end
        [out, err, status, timed_out]
      rescue Errno::ENOENT, Errno::EACCES => error
        ['', "#{error.class}: #{error.message}", nil, false]
      rescue StandardError => error
        ['', "#{error.class}: #{error.message}", nil, false]
      end

      def self.read_bounded(io, limit)
        data = +''
        loop do
          chunk = io.readpartial(65_536)
          if data.bytesize < limit
            data << chunk.byteslice(0, limit - data.bytesize)
          end
        end
      rescue EOFError, IOError, Errno::EIO
        data
      end

      def self.terminate_group(pid, signal)
        Process.kill(signal, -pid)
      rescue Errno::ESRCH, Errno::EPERM
        begin
          Process.kill(signal, pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
      end
    end
  end
end
