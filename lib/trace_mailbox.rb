require 'fileutils'
require 'tmpdir'
require 'fiddle'
require 'json'

class TraceMailbox
  ROOT = '/dev/shm/inntrace'
  VERSION = 1
  MAX_BYTES = 1_048_576
  CHANNELS = %w[job result heartbeat].freeze

  attr_reader :path

  def self.open
    unless File.readlines('/proc/self/mountinfo').any? { |line| line.split[4] == '/dev/shm' && line.split(' - ', 2).last.start_with?('tmpfs ') }
      raise '/dev/shm must be a Linux tmpfs mount'
    end
    begin
      Dir.mkdir(ROOT, 0700)
    rescue Errno::EEXIST
      stat = File.lstat(ROOT)
      raise 'Unsafe /dev/shm/inntrace directory' unless stat.directory? && stat.uid == Process.euid && stat.mode & 0777 == 0700
    end
    path = nil
    owner = nil
    with_root_lock do
      Dir.glob(File.join(ROOT, 'run-*')).each do |old|
        next unless File.lstat(old).directory?
        File.open(File.join(old, '.owner'), File::RDWR | File::CREAT | File::NOFOLLOW, 0600) do |lock|
          FileUtils.remove_entry_secure(old) if lock.flock(File::LOCK_EX | File::LOCK_NB)
        end
      rescue Errno::ENOENT
        # A different coordinator finished cleanup after the directory listing.
      end
      path = Dir.mktmpdir('run-', ROOT)
      owner = File.open(File.join(path, '.owner'), File::RDWR | File::CREAT | File::NOFOLLOW, 0600)
      owner.flock(File::LOCK_EX)
    end
    yield path, owner
  ensure
    begin
      with_root_lock { FileUtils.remove_entry_secure(path) if File.directory?(path) } if path
    ensure
      owner&.close
    end
  end

  def self.with_root_lock
    File.open(File.join(ROOT, '.create.lock'), File::RDWR | File::CREAT | File::NOFOLLOW, 0600) do |guard|
      guard.flock(File::LOCK_EX)
      yield
    end
  end
  private_class_method :with_root_lock

  def self.arm_parent_death(parent_pid)
    prctl = Fiddle::Function.new(Fiddle::Handle::DEFAULT['prctl'],
      [Fiddle::TYPE_INT, *Array.new(4, Fiddle::TYPE_LONG)], Fiddle::TYPE_INT)
    # PR_SET_PDEATHSIG: kill even a stopped worker if its coordinator dies.
    exit! 1 unless prctl.call(1, Signal.list.fetch('KILL'), 0, 0, 0).zero? && Process.ppid == parent_pid
  end

  def initialize(run_path, worker_id)
    @path = File.join(run_path, worker_id)
    Dir.mkdir(@path, 0700)
  end

  def publish(channel, type, worker_id, payload = {}, replace: false)
    message = payload.merge('version' => VERSION, 'type' => type, 'worker_id' => worker_id)
    body = JSON.generate(message)
    raise 'Oversized IPC message' if body.bytesize > MAX_BYTES
    locked(channel) do |target|
      raise 'Unread IPC message' if !replace && File.exist?(target)
      staging = "#{target}.new"
      File.open(staging, File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0600) { |io| io.write(body) }
      File.rename(staging, target)
    end
  end

  def take(channel)
    return unless File.exist?(File.join(path, "#{channel}.json"))
    locked(channel, nonblocking: true) do |target|
      next unless File.exist?(target)
      body = File.open(target, File::RDONLY | File::NOFOLLOW) { |io| io.read(MAX_BYTES + 1) }.to_s
      File.unlink(target)
      raise 'Oversized IPC message' if body.bytesize > MAX_BYTES
      begin
        JSON.parse(body)
      rescue JSON::ParserError, EncodingError
        raise 'Invalid IPC message'
      end
    end
  end

  # Only the coordinator writes this gate; workers read the last complete value.
  def self.hold_starts(run_path, provider, until_at)
    path = File.join(run_path, "hold-#{provider}")
    File.open("#{path}.new", File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0600) do |io|
      io.write(Integer(until_at).to_s)
    end
    File.rename("#{path}.new", path)
  end

  def self.hold_until(run_path, provider)
    Integer(File.read(File.join(run_path, "hold-#{provider}")), 10)
  rescue Errno::ENOENT
    0
  end

  # Enforce actual starts across the eight workers after HTTP connection setup.
  # Avoid sleeping with the lock held, so a stopped worker cannot block the gate
  # while merely waiting for spacing. The coordinator never needs this lock.
  def self.start_gate(run_path, provider, spacing, &allowed)
    lambda do
      if spacing.zero?
        allowed.call
        next
      end
      File.open(File.join(run_path, "start-#{provider}"), File::RDWR | File::CREAT | File::NOFOLLOW, 0600) do |io|
        loop do
          allowed.call
          unless io.flock(File::LOCK_EX | File::LOCK_NB)
            sleep 0.025
            next
          end
          begin
            allowed.call
            io.rewind
            previous = Float(io.read, exception: false)
            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            delay = previous ? previous + spacing - now : 0
            if delay <= 0
              io.rewind
              io.write(now.to_s)
              io.truncate(io.pos)
              io.flush
              break
            end
          ensure
            io.flock(File::LOCK_UN)
          end
          sleep [delay, 0.25].min
        end
      end
    end
  end

  private

  def locked(channel, nonblocking: false)
    raise 'Unknown IPC channel' unless CHANNELS.include?(channel)
    File.open(File.join(path, "#{channel}.lock"), File::RDWR | File::CREAT | File::NOFOLLOW, 0600) do |lock|
      return unless lock.flock(File::LOCK_EX | (nonblocking ? File::LOCK_NB : 0))
      yield File.join(path, "#{channel}.json")
    end
  end
end
