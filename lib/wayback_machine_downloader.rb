# encoding: UTF-8

require 'thread'
require 'net/http'
require 'fileutils'
require 'json'
require 'pathname'
require 'concurrent-ruby'
require 'logger'
require 'zlib'
require 'stringio'
require 'digest'
require 'etc'
require_relative 'wayback_machine_downloader/tidy_bytes'
require_relative 'wayback_machine_downloader/to_regex'
require_relative 'wayback_machine_downloader/archive_api'
require_relative 'wayback_machine_downloader/page_requisites'
require_relative 'wayback_machine_downloader/subdom_processor'
require_relative 'wayback_machine_downloader/url_rewrite'

begin
  require 'httpx'
  HTTPX_AVAILABLE = true
rescue LoadError
  HTTPX_AVAILABLE = false
end

class ConnectionPool
  MAX_AGE = 300
  CLEANUP_INTERVAL = 60
  DEFAULT_TIMEOUT = 30
  DEFAULT_READ_TIMEOUT = 120
  MAX_RETRIES = 3

  def initialize(size, timeout: DEFAULT_TIMEOUT, read_timeout: DEFAULT_READ_TIMEOUT)
    @timeout = timeout
    @read_timeout = read_timeout
    @pool = SizedQueue.new(size)
    size.times { @pool << nil }
    @cleanup_thread = schedule_cleanup
  end

  def with_connection
    entry = acquire_connection
    begin
      yield entry[:http]
    ensure
      release_connection(entry)
    end
  end

  def shutdown
    @cleanup_thread&.exit
    drain_pool do |entry|
      safe_finish(entry[:http]) if entry
    end
  end

  private

  def acquire_connection
    entry = @pool.pop
    if entry.nil? || stale?(entry)
      safe_finish(entry[:http]) if entry
      begin
        entry = build_connection_entry
      rescue StandardError
        @pool << nil
        raise
      end
    end
    entry
  end

  def release_connection(entry)
    if entry && stale?(entry)
      safe_finish(entry[:http])
      entry = nil
    end
    @pool << entry
  end

  def stale?(entry)
    return true if entry.nil? || entry[:http].nil?
    http = entry[:http]

    if HTTPX_AVAILABLE && http.is_a?(HTTPX::Session)
      Time.now - entry[:created_at] > MAX_AGE
    else
      !http.started? || (Time.now - entry[:created_at] > MAX_AGE)
    end
  end

  def build_connection_entry
    { http: create_connection, created_at: Time.now }
  end

  def safe_finish(http)
    return if http.nil?
    if HTTPX_AVAILABLE && http.is_a?(HTTPX::Session)
      http.close
    else
      http.finish if http&.started?
    end
  rescue StandardError
    nil
  end

  def drain_pool
    loop do
      entry = begin
        @pool.pop(true)
      rescue ThreadError
        break
      end
      yield(entry)
    end
  end

  def cleanup_old_connections
    entry = begin
      @pool.pop(true)
    rescue ThreadError
      return
    end
    if entry && stale?(entry)
      safe_finish(entry[:http])
      entry = nil
    end
    @pool << entry
  end

  def schedule_cleanup
    Thread.new do
      loop do
        cleanup_old_connections
        sleep CLEANUP_INTERVAL
      end
    end
  end

  def create_connection
    if HTTPX_AVAILABLE
      HTTPX.with(
        timeout: {
          connect_timeout: @timeout,
          read_timeout: @read_timeout,
          write_timeout: @timeout
        }
      )
    else
      http = Net::HTTP.new("web.archive.org", 443)
      http.use_ssl = true
      http.read_timeout = @read_timeout
      http.open_timeout = @timeout
      http.keep_alive_timeout = 30
      http.max_retries = MAX_RETRIES

      retries = 0
      begin
        http.start
      rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNRESET, Errno::ETIMEDOUT,
             Errno::ECONNREFUSED, SocketError => e
        if retries < MAX_RETRIES
          retries += 1
          sleep(2 * retries)
          retry
        else
          raise e
        end
      end

      http
    end
  end
end

class WaybackMachineDownloader

  include ArchiveAPI
  include SubdomainProcessor
  include URLRewrite

  VERSION = "2.5.3"
  DEFAULT_TIMEOUT = 30
  MAX_RETRIES = 3
  RETRY_DELAY = 2
  RATE_LIMIT = 0.25  # Delay between requests in seconds
  CONNECTION_POOL_SIZE = 10
  MEMORY_BUFFER_SIZE = 16384  # 16KB chunks
  STATE_CDX_FILENAME = ".cdx.json"
  STATE_DB_FILENAME = ".downloaded.txt"

  REQUISITE_CONTENT_TYPE_EXTS = {
    'image/jpeg' => '.jpg',
    'image/jpg' => '.jpg',
    'image/png' => '.png',
    'image/gif' => '.gif',
    'image/webp' => '.webp',
    'image/svg+xml' => '.svg',
    'image/x-icon' => '.ico',
    'image/vnd.microsoft.icon' => '.ico',
    'image/bmp' => '.bmp',
    'image/avif' => '.avif',
    'text/css' => '.css',
    'text/javascript' => '.js',
    'application/javascript' => '.js',
    'application/x-javascript' => '.js',
    'application/json' => '.json',
    'font/woff' => '.woff',
    'font/woff2' => '.woff2',
    'font/ttf' => '.ttf',
    'font/otf' => '.otf',
    'application/font-woff' => '.woff',
    'application/font-woff2' => '.woff2',
    'application/pdf' => '.pdf',
    'video/mp4' => '.mp4',
    'video/webm' => '.webm',
    'audio/mpeg' => '.mp3',
    'audio/ogg' => '.ogg'
  }.freeze


  attr_accessor :base_url, :exact_url, :directory, :all_timestamps,
    :from_timestamp, :to_timestamp, :only_filter, :exclude_filter,
    :all, :keep_duplicates, :maximum_pages, :threads_count, :logger, :reset, :keep, :rewrite,
    :snapshot_at, :page_requisites

  def initialize params
    validate_params(params)
    @base_url = params[:base_url]&.tidy_bytes
    @exact_url = params[:exact_url]
    if params[:directory]
      sanitized_dir = params[:directory].tidy_bytes
      @directory = File.expand_path(sanitized_dir)
    else
      @directory = nil
    end
    @all_timestamps = params[:all_timestamps]
    @from_timestamp = params[:from_timestamp].to_i
    @to_timestamp = params[:to_timestamp].to_i
    @only_filter = params[:only_filter]
    @exclude_filter = params[:exclude_filter]
    @all = params[:all]
    @keep_duplicates = params[:keep_duplicates] || false
    @maximum_pages = params[:maximum_pages] ? params[:maximum_pages].to_i : 100
    default_threads = begin
      [Etc.nprocessors, 4].max
    rescue StandardError
      4
    end
    threads_param = params[:threads_count] ? params[:threads_count].to_i : 0
    threads_param = default_threads if threads_param <= 0
    @threads_count = [threads_param, 1].max
    @rewritten = params[:rewritten]
    @reset = params[:reset]
    @keep = params[:keep]
    explicit_timeout = params[:timeout]&.to_i
    explicit_timeout = nil if explicit_timeout && explicit_timeout <= 0
    @timeout = explicit_timeout || DEFAULT_TIMEOUT
    read_timeout = explicit_timeout || ConnectionPool::DEFAULT_READ_TIMEOUT
    @logger = setup_logger
    @failed_downloads = Concurrent::Array.new
    @connection_pool = ConnectionPool.new(CONNECTION_POOL_SIZE, timeout: @timeout, read_timeout: read_timeout)
    @db_mutex = Mutex.new
    @rewrite = params[:rewrite] || false
    @delay = params[:delay] ? params[:delay].to_f : 0.0
    @recursive_subdomains = params[:recursive_subdomains] || false
    @subdomain_depth = params[:subdomain_depth] || 1
    @snapshot_at = params[:snapshot_at] ? params[:snapshot_at].to_i : nil
    @max_retries = params[:max_retries] ? params[:max_retries].to_i : MAX_RETRIES
    @page_requisites = params[:page_requisites] || false
    @pending_jobs = Concurrent::AtomicFixnum.new(0)

    @db_buffer = []
    @db_buffer_mutex = Mutex.new
    @db_last_flush = Time.now
    @db_flush_threshold = 50  # flush to disk every 50 completed files
    @db_flush_interval = 5.0  # or flush every 5 seconds even if count isn't met

    # URL for rejecting invalid/unencoded wayback urls
    @url_regexp = /^(([A-Za-z][A-Za-z0-9+.-]*):((\/\/(((([A-Za-z0-9._~-])|(%[ABCDEFabcdef0-9][ABCDEFabcdef0-9])|([!$&'('')'*+,;=]))+)(:([0-9]*))?)(((\/((([A-Za-z0-9._~-])|(%[ABCDEFabcdef0-9][ABCDEFabcdef0-9])|([!$&'('')'*+,;=])|:|@)*))*)))|((\/(((([A-Za-z0-9._~-])|(%[ABCDEFabcdef0-9][ABCDEFabcdef0-9])|([!$&'('')'*+,;=])|:|@)+)(\/((([A-Za-z0-9._~-])|(%[ABCDEFabcdef0-9][ABCDEFabcdef0-9])|([!$&'('')'*+,;=])|:|@)*))*)?))|((((([A-Za-z0-9._~-])|(%[ABCDEFabcdef0-9][ABCDEFabcdef0-9])|([!$&'('')'*+,;=])|:|@)+)(\/((([A-Za-z0-9._~-])|(%[ABCDEFabcdef0-9][ABCDEFabcdef0-9])|([!$&'('')'*+,;=])|:|@)*))*)))(\?((([A-Za-z0-9._~-])|(%[ABCDEFabcdef0-9][ABCDEFabcdef0-9])|([!$&'('')'*+,;=])|:|@)|\/|\?)*)?(\#((([A-Za-z0-9._~-])|(%[ABCDEFabcdef0-9][ABCDEFabcdef0-9])|([!$&'('')'*+,;=])|:|@)|\/|\?)*)?)$/

    handle_reset
  end

  def backup_name
    url_to_process = @base_url
    url_to_process = url_to_process.chomp('/*') if url_to_process&.end_with?('/*')

    raw = if url_to_process.include?('//')
      url_to_process.split('/')[2]
    else
      url_to_process
    end

    # if it looks like a wildcard pattern, normalize to a safe host-ish name
    if raw&.start_with?('*.')
      raw = raw.sub(/\A\*\./, 'all-')
    end

    # sanitize for Windows (and safe cross-platform) to avoid ENOTDIR on mkdir (colon in host:port)
    if Gem.win_platform?
      raw = raw.gsub(/[:*?"<>|]/, '_')
      raw = raw.gsub(/[ .]+\z/, '')
    else
      # still good practice to strip path separators (and maybe '*' for POSIX too)
      raw = raw.gsub(/[\/:*?"<>|]/, '_')
    end

    raw = 'site' if raw.nil? || raw.empty?
    raw
  end

  def backup_path
    if @directory
      # because @directory is already an absolute path, we just ensure it exists
      @directory
    else
      # ensure the default path is absolute and normalized
      cwd = Dir.pwd
      File.expand_path(File.join(cwd, 'websites', backup_name))
    end
  end

  def cdx_path
    File.join(backup_path, STATE_CDX_FILENAME)
  end

  def db_path
    File.join(backup_path, STATE_DB_FILENAME)
  end

  def handle_reset
    if @reset
      puts "Resetting download state..."
      FileUtils.rm_f(cdx_path)
      FileUtils.rm_f(db_path)
      puts "Removed state files: #{cdx_path}, #{db_path}"
    end
  end

  def match_only_filter file_url
    if @only_filter
      only_filter_regex = @only_filter.to_regex(detect: true)
      if only_filter_regex
        only_filter_regex =~ file_url
      else
        file_url.downcase.include? @only_filter.downcase
      end
    else
      true
    end
  end

  def match_exclude_filter file_url
    if @exclude_filter
      exclude_filter_regex = @exclude_filter.to_regex(detect: true)
      if exclude_filter_regex
        exclude_filter_regex =~ file_url
      else
        file_url.downcase.include? @exclude_filter.downcase
      end
    else
      false
    end
  end

  def get_all_snapshots_to_consider
    if File.exist?(cdx_path) && !@reset
      puts "Loading snapshot list from #{cdx_path}"
      begin
        snapshot_list_to_consider = JSON.parse(File.read(cdx_path))
        puts "Loaded #{snapshot_list_to_consider.length} snapshots from cache.\n\n"
        return Concurrent::Array.new(snapshot_list_to_consider)
      rescue => e
        puts "Error loading snapshot cache #{cdx_path}: #{e.message}. Refetching..."
        FileUtils.rm_f(cdx_path)
      end
    end

    snapshot_list_to_consider = Concurrent::Array.new
    original_to = @to_timestamp
    @to_timestamp = @snapshot_at if @snapshot_at

    puts "Getting snapshot pages from Wayback Machine API..."

    # fetch initial page (page 0)
    @connection_pool.with_connection do |connection|
      initial_list = get_raw_list_from_api(@base_url, 0, connection)
      if initial_list && !initial_list.empty?
        snapshot_list_to_consider.concat(initial_list)
        print "."
        $stdout.flush
      end
    end

    # sequentially fetch subsequent pages
    unless @exact_url || snapshot_list_to_consider.empty?
      page_index = 1
      while page_index < @maximum_pages
        result = nil
        @connection_pool.with_connection do |connection|
          result = get_raw_list_from_api(@base_url, page_index, connection)
        end

        if result.nil? || result.empty?
          break
        else
          snapshot_list_to_consider.concat(result)
          print "."
          $stdout.flush
          page_index += 1
        end
      end
    end

    puts " found #{snapshot_list_to_consider.length} snapshots."

    # save the fetched list to the cache file
    begin
      FileUtils.mkdir_p(File.dirname(cdx_path))
      File.write(cdx_path, JSON.pretty_generate(snapshot_list_to_consider.to_a))
      puts "Saved snapshot list to #{cdx_path}"
    rescue => e
      puts "Error saving snapshot cache to #{cdx_path}: #{e.message}"
    ensure
      # restore any previously set to-timestamp
      @to_timestamp = original_to
    end
    puts

    snapshot_list_to_consider
  end

  def extract_path_and_query(file_url)
    return "" if file_url.nil? || file_url.empty?
    normalized = file_url.match?(%r{\Ahttps?://}i) ? file_url : "http://#{file_url}"
    uri = URI.parse(normalized)
    # returns path + query
    path = uri.path.to_s
    path += "?#{uri.query}" if uri.query && !uri.query.empty?
    path.sub(%r{\A/}, '')
  rescue URI::InvalidURIError
    # for ill-formed URLs
    file_url.sub(%r{\Ahttps?://[^/]+/?}i, '').sub(%r{\A[^/]+/?}, '')
  end

  # Get a composite snapshot file list for a specific timestamp
  def get_composite_snapshot_file_list(target_timestamp)
    file_versions = {}
    get_all_snapshots_to_consider.each do |file_timestamp, file_url|
      next unless file_url.include?('/')
      next if file_timestamp.to_i > target_timestamp

      # allow empty path by treating missing tail as empty string
      raw_tail = extract_path_and_query(file_url)
      file_id = sanitize_and_prepare_id(raw_tail, file_url)
      next if file_id.nil?
      next if match_exclude_filter(file_url)
      next unless match_only_filter(file_url)

      if !file_versions[file_id] || file_versions[file_id][:timestamp].to_i < file_timestamp.to_i
        file_versions[file_id] = { file_url: file_url, timestamp: file_timestamp, file_id: file_id }
      end
    end
    file_versions.values
  end

  # Returns a list of files for the composite snapshot
  def get_file_list_composite_snapshot(target_timestamp)
    file_list = get_composite_snapshot_file_list(target_timestamp)
    # return a list sorted newest->oldest by timestamp
    file_list.sort_by { |v| v[:timestamp].to_s }.reverse
  end

  def get_file_list_curated
    file_list_curated = Hash.new
    get_all_snapshots_to_consider.each do |file_timestamp, file_url|
      next unless file_url.include?('/')

      raw_tail = extract_path_and_query(file_url)
      file_id = sanitize_and_prepare_id(raw_tail, file_url)
      if file_id.nil?
        puts "Malformed file url, ignoring: #{file_url}"
        next
      end

      if file_id.include?('<') || file_id.include?('>')
        puts "Invalid characters in file_id after sanitization, ignoring: #{file_url}"
      else
        if match_exclude_filter(file_url)
          puts "File url matches exclude filter, ignoring: #{file_url}"
        elsif !match_only_filter(file_url)
          puts "File url doesn't match only filter, ignoring: #{file_url}"
        elsif file_list_curated[file_id]
          unless file_list_curated[file_id][:timestamp].to_i > file_timestamp.to_i
            file_list_curated[file_id] = { file_url: file_url, timestamp: file_timestamp }
          end
        else
          file_list_curated[file_id] = { file_url: file_url, timestamp: file_timestamp }
        end
      end
    end
    file_list_curated
  end

  def get_file_list_all_timestamps
    file_list_curated = Hash.new
    get_all_snapshots_to_consider.each do |file_timestamp, file_url|
      next unless file_url.include?('/')

      raw_tail = extract_path_and_query(file_url)
      file_id = sanitize_and_prepare_id(raw_tail, file_url)
      if file_id.nil?
        puts "Malformed file url, ignoring: #{file_url}"
        next
      end

      file_id_and_timestamp_raw = [file_timestamp, file_id].join('/')
      file_id_and_timestamp = sanitize_and_prepare_id(file_id_and_timestamp_raw, file_url)
      if file_id_and_timestamp.nil?
        puts "Malformed file id/timestamp combo, ignoring: #{file_url}"
        next
      end

      if file_id_and_timestamp.include?('<') || file_id_and_timestamp.include?('>')
        puts "Invalid characters in file_id after sanitization, ignoring: #{file_url}"
      else
        if match_exclude_filter(file_url)
          puts "File url matches exclude filter, ignoring: #{file_url}"
        elsif !match_only_filter(file_url)
          puts "File url doesn't match only filter, ignoring: #{file_url}"
        elsif file_list_curated[file_id_and_timestamp]
          # duplicate combo, ignore silently (verbose flag not shown here)
        else
          file_list_curated[file_id_and_timestamp] = { file_url: file_url, timestamp: file_timestamp }
        end
      end
    end
    puts "file_list_curated: " + file_list_curated.count.to_s
    file_list_curated
  end


  def get_file_list_by_timestamp
    if @snapshot_at
      @file_list_by_snapshot_at ||= get_composite_snapshot_file_list(@snapshot_at)
    elsif @all_timestamps
      file_list_curated = get_file_list_all_timestamps
      file_list_curated.map do |file_remote_info|
        file_remote_info[1][:file_id] = file_remote_info[0]
        file_remote_info[1]
      end
    else
      file_list_curated = get_file_list_curated
      file_list_curated = file_list_curated.sort_by { |_,v| v[:timestamp].to_s }.reverse
      file_list_curated.map do |file_remote_info|
        file_remote_info[1][:file_id] = file_remote_info[0]
        file_remote_info[1]
      end
    end
  end

  def list_files
    # retrieval produces its own output
    @orig_stdout = $stdout
    $stdout = $stderr
    files = get_file_list_by_timestamp
    $stdout = @orig_stdout
    puts "["
    files[0...-1].each do |file|
      puts file.to_json + ","
    end
    puts files[-1].to_json
    puts "]"
  end

  def load_downloaded_ids
    downloaded_ids = Set.new
    if File.exist?(db_path) && !@reset
      puts "Loading list of already downloaded files from #{db_path}"
      begin
        File.foreach(db_path) do |line|
          id = line.strip
          # only trust DB entries that actually exist on disk; this helps when resuming
          path = local_path_for_file_id(id)
          if path && File.exist?(path)
            downloaded_ids.add(id)
          else
            puts "Found DB entry but file missing, will requeue: #{id}" if @logger && @logger.level == Logger::DEBUG
          end
        end
      rescue => e
        puts "Error reading downloaded files list #{db_path}: #{e.message}. Assuming no files downloaded."
        downloaded_ids.clear
      end
    end
    downloaded_ids
  end

  def append_to_db(file_id)
    flush_needed = false

    @db_buffer_mutex.synchronize do
      @db_buffer << file_id
      if @db_buffer.size >= @db_flush_threshold || (Time.now - @db_last_flush) >= @db_flush_interval
        flush_needed = true
      end
    end

    flush_db if flush_needed
  end

  def flush_db
    lines_to_write = nil

    @db_buffer_mutex.synchronize do
      return if @db_buffer.empty?
      lines_to_write = @db_buffer.dup
      @db_buffer.clear
      @db_last_flush = Time.now
    end

    return if lines_to_write.nil? || lines_to_write.empty?

    begin
      FileUtils.mkdir_p(File.dirname(db_path))
      File.open(db_path, 'a') do |f|
        lines_to_write.each { |id| f.puts(id) }
      end
    rescue StandardError => e
      @logger.error("Failed to write batch to #{db_path}: #{e.message}")

      @db_buffer_mutex.synchronize do
        @db_buffer.unshift(*lines_to_write)
      end
    end
  end

  def processing_files(pool, files_to_process)
    files_to_process.each do |file_remote_info|
      pool.post do
        download_success = false
        begin
          @connection_pool.with_connection do |connection|
            result_message, downloaded_path = download_file(file_remote_info, connection)
            # consider the download successful if we have a downloaded path present
            if downloaded_path && File.exist?(downloaded_path)
               download_success = true
            end
            @download_mutex.synchronize do
              @processed_file_count += 1
              # adjust progress message to reflect remaining files
              progress_message = result_message.sub(/\(#{@processed_file_count}\/\d+\)/, "(#{@processed_file_count}/#{@total_to_download})") if result_message
              puts progress_message if progress_message
            end
          end
          # append to DB only after successful download outside the connection block
          if download_success
            append_to_db(file_remote_info[:file_id])
          end
        rescue => e
          @logger.error("Error processing file #{file_remote_info[:file_url]}: #{e.message}")
           @download_mutex.synchronize do
              @processed_file_count += 1
           end
        end
        sleep(RATE_LIMIT)
      end
    end
  end

  @@engine_printed = false

  def download_files
    start_time = Time.now

    unless @@engine_printed
      engine_name = HTTPX_AVAILABLE ? "HTTPX" : "Net::HTTP"
      puts "Connection engine used: #{color(engine_name, :green)}"
      @@engine_printed = true
    end

    puts "Downloading #{@base_url} to #{backup_path} from Wayback Machine archives."

    FileUtils.mkdir_p(backup_path)

    # Load the list of files to potentially download
    files_to_download = file_list_by_timestamp

    if files_to_download.empty?
      puts "No files found matching criteria."
      cleanup
      return
    end

    total_files = files_to_download.count
    puts "#{total_files} files found matching criteria."

    # Load IDs of already downloaded files
    downloaded_ids = load_downloaded_ids

    # We use a thread-safe Set to track what we have queued/downloaded in this session
    # to avoid infinite loops with page requisites
    @session_downloaded_ids = Concurrent::Set.new
    downloaded_ids.each { |id| @session_downloaded_ids.add(id) }

    files_to_process = files_to_download.reject do |file_info|
      downloaded_ids.include?(file_info[:file_id])
    end

    remaining_count = files_to_process.count
    skipped_count = total_files - remaining_count

    if skipped_count > 0
      puts "Found #{skipped_count} previously downloaded files, skipping them."
    end

    if remaining_count == 0 && !@page_requisites
      puts "All matching files have already been downloaded."
      cleanup
      return
    end

    puts "#{remaining_count} files to download."

    @processed_file_count = 0
    @total_to_download = remaining_count
    @download_mutex = Mutex.new

    thread_count = [@threads_count, CONNECTION_POOL_SIZE].min
    @worker_pool = Concurrent::FixedThreadPool.new(thread_count)

    # initial batch
    files_to_process.each do |file_remote_info|
      @session_downloaded_ids.add(file_remote_info[:file_id])
      submit_download_job(file_remote_info)
    end

    # print a header for the download phase
    puts "\n#{color("Processing downloads:", :white)}"
    $stdout.flush

    # wait for all jobs to finish
    loop do
      sleep 0.5
      break if @pending_jobs.value == 0
    end

    @worker_pool.shutdown
    @worker_pool.wait_for_termination

    end_time = Time.now
    puts "\nDownload finished in #{(end_time - start_time).round(2)}s."

    # process subdomains if enabled
    if @recursive_subdomains
      subdomain_start_time = Time.now
      process_subdomains
      subdomain_end_time = Time.now
      subdomain_time = (subdomain_end_time - subdomain_start_time).round(2)
      puts "Subdomain processing finished in #{subdomain_time}s."
    end

    puts "Results saved in #{backup_path}"
    cleanup
  end

  # helper to submit jobs and increment the counter
  def submit_download_job(file_remote_info)
    @pending_jobs.increment
    @worker_pool.post do
      begin
        process_single_file(file_remote_info)
      ensure
        @pending_jobs.decrement
      end
    end
  end

  def process_single_file(file_remote_info)
    download_success = false
    downloaded_path = nil

    # if delay was set by the user
    sleep(@delay) if @delay > 0

    # fast-path for resumed runs: if file already exists locally, avoid HTTP work entirely
    existing_path = local_path_for_file_id(file_remote_info[:file_id])
    if existing_path && File.exist?(existing_path)
      result_message = "#{color("[EXISTS]", :cyan)} #{file_remote_info[:file_url]} (#{@processed_file_count + 1}/#{@total_to_download})"
      @download_mutex.synchronize do
        @processed_file_count += 1 if @processed_file_count < @total_to_download
        puts result_message
      end

      append_to_db(file_remote_info[:file_id])

      if @page_requisites && !file_remote_info[:is_requisite] && File.extname(existing_path) =~ /\.(html?|shtml|php|asp|aspx|ashx|jsp|do|action|cgi|pl|cfm)$/i
        process_page_requisites(existing_path, file_remote_info)
      end
      return
    end

    @connection_pool.with_connection do |connection|
      result_message, downloaded_path = download_file(file_remote_info, connection)

      if downloaded_path && File.exist?(downloaded_path)
         download_success = true
      end

      @download_mutex.synchronize do
        @processed_file_count += 1 if @processed_file_count < @total_to_download
        # only print if it's a "User" file or a requisite we found
        puts result_message if result_message
      end
    end

    if download_success
      append_to_db(file_remote_info[:file_id])

      if @page_requisites && !file_remote_info[:is_requisite] && downloaded_path && File.extname(downloaded_path) =~ /\.(html?|php|asp|aspx|jsp)$/i
        process_page_requisites(downloaded_path, file_remote_info)
      end
    end
  rescue => e
    @logger.error("Error processing file #{file_remote_info[:file_url]}: #{e.message}")
  end

  def process_page_requisites(file_path, parent_remote_info)
    return unless File.exist?(file_path)

    content = File.read(file_path)
    content = content.force_encoding('UTF-8').scrub

    assets = PageRequisites.extract(content)

    # prepare base URI for resolving relative paths
    parent_raw = parent_remote_info[:file_url]
    parent_raw = "http://#{parent_raw}" unless parent_raw.match?(%r{\Ahttps?://}i)

    begin
      base_uri = URI(parent_raw)
      # calculate the "root" host of the site we are downloading to compare later
      current_project_host = URI("http://" + @base_url.gsub(%r{\Ahttps?://}i, '')).host
    rescue URI::InvalidURIError
      return
    end

    parent_timestamp = parent_remote_info[:timestamp]

    assets.each do |asset_rel_url|
      begin
        # resolve full URL (handles relative paths like "../img/logo.png")
        resolved_uri = base_uri + asset_rel_url

        # detect if the asset URL is already a Wayback "web/<timestamp>/.../https://..." embed
        asset_timestamp = parent_timestamp
        if resolved_uri.path =~ %r{\A/web/([0-9]{4,})[^/]*/(https?://.+)\z}
          embedded_ts = $1
          begin
            orig_uri = URI($2)
            resolved_uri = orig_uri
            asset_timestamp = embedded_ts.to_i
          rescue URI::InvalidURIError
            # fall back to original resolved_uri and parent timestamp
          end
        end

        next unless resolved_uri.host && %w[http https].include?(resolved_uri.scheme&.downcase)

        # construct the original URL to query the Wayback API
        asset_wbm_url = "#{resolved_uri.scheme}://#{resolved_uri.host}#{resolved_uri.path}"
        asset_wbm_url += "?#{resolved_uri.query}" if resolved_uri.query && !resolved_uri.query.empty?

        # construct the local file ID before hitting CDX
        # so we skip already-queued assets fast
        if resolved_uri.host.downcase == current_project_host&.downcase
          asset_path = resolved_uri.path.to_s
          asset_path = asset_path[1..-1] if asset_path.start_with?('/')
          asset_file_id = asset_path
          asset_file_id += "?#{resolved_uri.query}" if resolved_uri.query && !resolved_uri.query.empty?
        else
          # keep domain folder for cross-host assets (e.g. cdn.google.com/jquery.js)
          asset_file_id = asset_wbm_url
        end

        next if asset_file_id.empty?
      rescue URI::InvalidURIError, StandardError
        next
      end

      asset_id = sanitize_and_prepare_id(asset_file_id, asset_wbm_url)
      next if @session_downloaded_ids.include?(asset_id)

      # attempt to find the best snapshot timestamp for this asset to increase hit rate
      begin
        @connection_pool.with_connection do |connection|
          snapshots = get_raw_list_from_api(asset_wbm_url, 0, connection, exact: true)
          if snapshots && snapshots.any?
            # choose the most recent snapshot at or before the
            # parent page timestamp, else use the latest available
            chosen = snapshots.select { |ts, _| ts.to_i <= parent_timestamp.to_i }.max_by { |s| s[0].to_i } || snapshots.max_by { |s| s[0].to_i }
            asset_timestamp = chosen[0].to_i if chosen
          end
        end
      rescue => e
        @logger.warn("Failed to query CDX for #{asset_wbm_url}: #{e.message}") if @logger
      end

      # re-check after CDX lookup in case another thread queued the same asset concurrently
      unless @session_downloaded_ids.include?(asset_id)
        @session_downloaded_ids.add(asset_id)

        new_file_info = {
          file_url: asset_wbm_url,
          timestamp: asset_timestamp,
          file_id: asset_id,
          is_requisite: true
        }

        @download_mutex.synchronize do
          @total_to_download += 1
          puts "Queued requisite: #{asset_file_id} (#{asset_wbm_url} @ #{asset_timestamp})"
        end

        submit_download_job(new_file_info)
      end
    end
  end

  def structure_dir_path dir_path
    begin
      # check if it's already a directory; if not, try to create it
      FileUtils::mkdir_p dir_path unless File.directory? dir_path
    rescue Errno::EEXIST, Errno::ENOTDIR => e
      file_already_existing = nil
      check_path = dir_path

      # walk up the path to find the specific file that is blocking directory creation
      while check_path != "." && check_path != "/"
        if File.exist?(check_path) && !File.directory?(check_path)
          file_already_existing = check_path
          break
        end
        parent = File.dirname(check_path)
        break if parent == check_path
        check_path = parent
      end

      if file_already_existing
        file_already_existing_temporary = file_already_existing + '.temp'
        file_already_existing_permanent = file_already_existing + '/index.html'

        FileUtils::mv file_already_existing, file_already_existing_temporary
        FileUtils::mkdir_p file_already_existing
        FileUtils::mv file_already_existing_temporary, file_already_existing_permanent

        puts "#{file_already_existing} -> #{file_already_existing_permanent}"
        # retry the directory creation now that the path is clear
        structure_dir_path dir_path
      else
        raise "Unhandled directory restructure error: #{e.message}"
      end
    end
  end

  def rewrite_local_files
    puts "Scanning #{backup_path} for files to rewrite..."
    files = Dir.glob(File.join(backup_path, "**/*.{html,htm,shtml,css,js,php,asp,aspx,ashx,jsp,do,action,cgi,pl,cfm}"))

    puts "Found #{files.size} files. Rewriting links for local browsing..."

    pool = Concurrent::FixedThreadPool.new(@threads_count)
    progress = Concurrent::AtomicFixnum.new(0)

    files.each do |file_path|
      pool.post do
        rewrite_urls_to_relative(file_path)
        current = progress.increment
        print "\rProgress: #{current}/#{files.size}" if current % 100 == 0
      end
    end

    pool.shutdown
    pool.wait_for_termination
    puts "\nFinished rewriting all files."
  end

  def rewrite_urls_to_relative(file_path)
    return unless File.exist?(file_path)

    file_ext = File.extname(file_path).downcase

    begin
      content = File.binread(file_path)

      # detect encoding for HTML/server-rendered files
      if %w[.html .htm .php .asp .jsp .shtml].include?(file_ext)
        encoding_match = content.match(/<meta.*?charset=["'\s]?([^"'\s>;]+)/i)
        encoding_name = encoding_match ? encoding_match.captures.first : 'UTF-8'

        begin
          encoding = Encoding.find(encoding_name)
        rescue ArgumentError
          encoding = Encoding::UTF_8
        end

        content.force_encoding(encoding)
      else
        content.force_encoding('UTF-8')
      end

      # convert the content to valid UTF-8
      if !content.valid_encoding? || content.encoding != Encoding::UTF_8
        begin
          content = content.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: '')
        rescue Encoding::UndefinedConversionError, Encoding::InvalidByteSequenceError, ArgumentError
          content = content.tidy_bytes
        end
      end

      root_prefix = site_root_relative_prefix(file_path)

      # URLs in HTML attributes
      content = rewrite_html_attr_urls(content, root_prefix)

      # URLs in CSS
      content = rewrite_css_urls(content, root_prefix)

      # URLs in JavaScript
      content = rewrite_js_urls(content, root_prefix)

      # save the modified content back to the file
      File.binwrite(file_path, content)
      puts "Rewrote URLs in #{file_path} to be relative."
    rescue Errno::ENOENT => e
      @logger.warn("Error reading file #{file_path}: #{e.message}")
    rescue StandardError => e
      @logger.error("Failed to rewrite URLs in #{file_path}: #{e.message}")
    end
  end

  def site_root_relative_prefix(file_path)
    file_dir = File.dirname(File.expand_path(file_path))
    root_dir = File.expand_path(backup_path)

    begin
      relative_dir = Pathname.new(file_dir).relative_path_from(Pathname.new(root_dir)).to_s
    rescue ArgumentError
      return './'
    end

    return './' if relative_dir == '.' || relative_dir.empty?

    depth = relative_dir.split(/[\\\/]+/).reject(&:empty?).length
    return './' if depth <= 0

    '../' * depth
  end

  def download_file (file_remote_info, http)
    current_encoding = "".encoding
    file_url = file_remote_info[:file_url].encode(current_encoding)
    file_id = file_remote_info[:file_id]
    file_timestamp = file_remote_info[:timestamp]

    # sanitize file_id to ensure it is a valid path component
    raw_path_elements = file_id.split('/')

    sanitized_path_elements = raw_path_elements.map do |element|
      if Gem.win_platform?
        # for Windows, we need to sanitize path components to avoid invalid characters
        # this prevents issues with file names that contain characters not allowed in
        # Windows file systems. See # https://docs.microsoft.com/en-us/windows/win32/fileio/naming-a-file#naming-conventions
        element.gsub(/[:\*?"<>\|\&\=\/\\]/) { |match| '%' + match.ord.to_s(16).upcase }
      else
        element
      end
    end

    current_backup_path = backup_path

    if file_id == ""
      dir_path = current_backup_path
      file_path = File.join(dir_path, 'index.html')
    elsif file_url[-1] == '/' || (sanitized_path_elements.last && !sanitized_path_elements.last.include?('.'))
      # if file_id is a directory, we treat it as such
      dir_path = File.join(current_backup_path, *sanitized_path_elements)
      file_path = File.join(dir_path, 'index.html')
    else
      # if file_id is a file, we treat it as such
      filename = sanitized_path_elements.pop
      dir_path = File.join(current_backup_path, *sanitized_path_elements)
      file_path = File.join(dir_path, filename)
    end

    unless path_inside_backup?(file_path)
      @logger&.warn("Skipped #{file_url}: resolved path escapes backup directory")
      return ["#{color("[SKIPPED]", :yellow)} #{file_url} (unsafe path)", nil]
    end

    is_requisite = !!file_remote_info[:is_requisite]
    allow_ext_from_content_type = is_requisite &&
                                  file_id != "" &&
                                  file_url[-1] != '/' &&
                                  sanitized_path_elements.last &&
                                  !sanitized_path_elements.last.include?('.')

    # check existence *before* download attempt
    # this handles cases where a file was created manually or by a previous partial run without a .db entry
    if File.exist?(file_path)
      return ["#{color("[EXISTS]", :cyan)} #{file_url} (#{@processed_file_count + 1}/#{@total_to_download})", file_path]
    end

    if allow_ext_from_content_type && (existing_asset = find_extensionless_asset_on_disk(dir_path))
      return ["#{color("[EXISTS]", :cyan)} #{file_url} (#{@processed_file_count + 1}/#{@total_to_download})", existing_asset]
    end

    begin
      status, saved_path = download_with_retry(
        file_path,
        file_url,
        file_timestamp,
        http,
        0,
        allow_ext_from_content_type: allow_ext_from_content_type
      )
      saved_path ||= file_path

      case status
      when :saved
        if @rewrite && File.extname(saved_path) =~ /\.(html?|shtml|css|js|php|asp|aspx|jsp|cgi|pl)$/i
          rewrite_urls_to_relative(saved_path)
        end
        return ["#{color("[SAVED]", :green)}  #{file_url} (#{@processed_file_count + 1}/#{@total_to_download})", saved_path]
      when :skipped_not_found
        return ["#{color("[NOT FOUND]", :yellow)} #{file_url} (#{@processed_file_count + 1}/#{@total_to_download})", nil]
      else
        # ideally, this case should not be reached if download_with_retry behaves as expected
        return ["#{color("[UNKNOWN]", :magenta)} #{file_url} (#{@processed_file_count + 1}/#{@total_to_download})", nil]
      end
    rescue StandardError => e
      msg = "#{color("[FAILED]", :red)}  #{file_url} # #{e} (#{@processed_file_count + 1}/#{@total_to_download})"
      if File.exist?(file_path) && File.size(file_path) == 0
        File.delete(file_path)
        msg += "\n#{file_path} was empty and was removed."
      end
      return [msg, nil]
    end
  end

  def find_extensionless_asset_on_disk(base_path)
    REQUISITE_CONTENT_TYPE_EXTS.values.uniq.each do |ext|
      candidate = "#{base_path}#{ext}"
      return candidate if File.file?(candidate) && path_inside_backup?(candidate)
    end
    nil
  end

  def extract_content_type(response, connection)
    raw = if defined?(HTTPX_AVAILABLE) && HTTPX_AVAILABLE && connection.is_a?(HTTPX::Session)
            response.headers['content-type']
          else
            response['content-type']
          end
    Array(raw).first.to_s.split(';', 2).first.to_s.strip.downcase
  end

  # derive the local filesystem path for a sanitized `file_id` stored in the DB
  def local_path_for_file_id(file_id)
    return nil if file_id.nil?
    current_backup_path = backup_path

    # file_id coming from DB is expected to already be sanitized
    raw_path_elements = file_id.split('/')

    if file_id == ""
      dir_path = current_backup_path
      return File.join(dir_path, 'index.html')
    elsif file_id[-1] == '/' || (raw_path_elements.last && !raw_path_elements.last.include?('.'))
      dir_path = File.join(current_backup_path, *raw_path_elements)
      default_path = File.join(dir_path, 'index.html')
      return default_path if File.exist?(default_path)

      if file_id[-1] != '/' && path_inside_backup?(dir_path)
        existing_asset = find_extensionless_asset_on_disk(dir_path)
        return existing_asset if existing_asset
      end

      return default_path
    else
      filename = raw_path_elements.pop
      dir_path = File.join(current_backup_path, *raw_path_elements)
      file_path = File.join(dir_path, filename)
    end

    return nil unless path_inside_backup?(file_path)

    file_path
  end

  def path_inside_backup?(path)
    root = File.expand_path(backup_path)
    File.expand_path(path).start_with?(root + File::SEPARATOR)
  end

  def color(text, color_code)
    return text if Gem.win_platform? && !ENV['ENABLE_ANSI']
    codes = { red: 31, green: 32, yellow: 33, blue: 34, magenta: 35, cyan: 36, white: 37 }
    "\e[#{codes[color_code]}m#{text}\e[0m"
  end

  def file_queue
    @file_queue ||= file_list_by_timestamp.each_with_object(Queue.new) { |file_info, q| q << file_info }
  end

  def file_list_by_timestamp
    if @snapshot_at
      @file_list_by_snapshot_at ||= get_composite_snapshot_file_list(@snapshot_at)
    elsif @all_timestamps
      file_list_curated = get_file_list_all_timestamps
      file_list_curated.map do |file_remote_info|
        file_remote_info[1][:file_id] = file_remote_info[0]
        file_remote_info[1]
      end
    else
      file_list_curated = get_file_list_curated
      file_list_curated = file_list_curated.sort_by { |_,v| v[:timestamp].to_s }.reverse
      file_list_curated.map do |file_remote_info|
        file_remote_info[1][:file_id] = file_remote_info[0]
        file_remote_info[1]
      end
    end
  end

  private

  def validate_params(params)
    raise ArgumentError, "Base URL is required" unless params[:base_url]
    raise ArgumentError, "Maximum pages must be positive" if params[:maximum_pages] && params[:maximum_pages].to_i <= 0
  end

  def setup_logger
    logger = Logger.new(STDOUT)
    logger.level = ENV['DEBUG'] ? Logger::DEBUG : Logger::INFO
    logger.formatter = proc do |severity, datetime, progname, msg|
      "#{datetime.strftime('%Y-%m-%d %H:%M:%S')} [#{severity}] #{msg}\n"
    end
    logger
  end

  # safely sanitize a file id (or id+timestamp)
  def sanitize_and_prepare_id(raw, file_url)
    return nil if raw.nil?
    return ""  if raw.empty?
    original = raw.dup
    begin
      # work on a binary copy to avoid premature encoding errors
      raw = raw.dup.force_encoding(Encoding::BINARY)

      # percent-decode (repeat until stable in case of double-encoding)
      loop do
        decoded = raw.gsub(/%([0-9A-Fa-f]{2})/) { [$1].pack('H2') }
        break if decoded == raw
        raw = decoded
      end

      # try tidy_bytes
      begin
        raw = raw.tidy_bytes
      rescue StandardError
        # fallback: scrub to UTF-8
        raw = raw.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: '')
      end

      # ensure UTF-8 and scrub again
      unless raw.encoding == Encoding::UTF_8 && raw.valid_encoding?
        raw = raw.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: '')
      end

      # strip HTML/comment artifacts & control chars
      raw.gsub!(/<!--+/, '')
      raw.gsub!(/[\x00-\x1F]/, '')

      # split query; hash it for stable short name
      path_part, query_part = raw.split('?', 2)
      if query_part && !query_part.empty?
        q_digest = Digest::SHA256.hexdigest(query_part)[0, 12]
        if path_part.include?('.')
          pre, _sep, post = path_part.rpartition('.')
          path_part = "#{pre}__q#{q_digest}.#{post}"
        else
          path_part = "#{path_part}__q#{q_digest}"
        end
      end
      raw = path_part

      # collapse slashes & trim leading slash
      raw.gsub!(%r{/+}, '/')
      raw.sub!(%r{\A/}, '')

      # segment-wise sanitation
      raw = raw.split('/').map do |segment|
        seg = segment.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: '')
        seg = seg.gsub(/[:*?"<>|\\]/) { |c| "%#{c.ord.to_s(16).upcase}" }
        seg = seg.gsub(/[ .]+\z/, '') if Gem.win_platform?
        seg = '*' if seg == '.' || seg == '..'
        seg.empty? ? '_' : seg
      end.join('/')

      # remove any remaining angle brackets
      raw.tr!('<>', '')

      # final fallback if empty
      raw = "file__#{Digest::SHA1.hexdigest(original)[0,10]}" if raw.nil? || raw.empty?

      raw
    rescue => e
      @logger&.warn("Failed to sanitize file id from #{file_url}: #{e.message}")
      # deterministic fallback – never return nil so caller won’t mark malformed
      "file__#{Digest::SHA1.hexdigest(original)[0,10]}"
    end
  end

  def build_wayback_url(source_url, file_timestamp)
    source = source_url.to_s
    return source if wayback_archive_url?(source)

    if source.start_with?('/web/')
      return "https://web.archive.org#{source}"
    end

    if @rewritten
      "https://web.archive.org/web/#{file_timestamp}/#{source}"
    else
      "https://web.archive.org/web/#{file_timestamp}id_/#{source}"
    end
  end

  def wayback_archive_url?(url)
    url.to_s.match?(%r{\Ahttps?://web\.archive\.org/web/})
  end

  def extract_original_url(url)
    match = url.to_s.match(%r{\Ahttps?://web\.archive\.org/web/\d{1,14}(?:[a-z_]*)/(https?://.+)\z})
    match && match[1]
  end

  def resolve_redirect_source(current_source_url, location)
    return nil if location.nil? || location.empty?

    location = location.to_s
    return location if wayback_archive_url?(location)

    if location.start_with?('/web/')
      return "https://web.archive.org#{location}"
    end

    base_url = extract_original_url(current_source_url) || current_source_url.to_s
    URI.join(base_url, location).to_s
  rescue URI::InvalidURIError
    location
  end

  # wrap URL in parentheses if it contains characters that commonly break unquoted
  # Windows CMD usage (e.g., &). This is only for display; user still must quote
  # when invoking manually.
  def safe_display_url(url)
    return url unless url && url.match?(/[&]/)
    "(#{url})"
  end

  def download_with_retry(file_path, file_url, file_timestamp, connection, redirect_count = 0, allow_ext_from_content_type: false)
    retries = 0
    begin
      wayback_url = build_wayback_url(file_url, file_timestamp)

      # Escape characters that are not valid in URI()
      wayback_url = wayback_url.gsub(' ', '%20').gsub('[', '%5B').gsub(']', '%5D')

      # check for Windows path length limit
      if Gem.win_platform? && file_path.length > 255
        @logger.warn("Skipped #{file_url}: Path too long for Windows (#{file_path.length} chars)")
        @failed_downloads << {url: file_url, error: "Path too long for Windows"}
        return [:skipped_not_found, nil]
      end

      # reject invalid/unencoded wayback_url, behaving as if the resource weren't found
      if not @url_regexp.match?(wayback_url)
        @logger.warn("Skipped #{file_url}: invalid URL")
        return [:skipped_not_found, nil]
      end

      resolve_target_path = lambda do |response|
        target = file_path
        if allow_ext_from_content_type
          mime = extract_content_type(response, connection)
          ext = REQUISITE_CONTENT_TYPE_EXTS[mime]
          if ext
            candidate = "#{File.dirname(file_path)}#{ext}"
            target = candidate if path_inside_backup?(candidate)
          end
        end
        structure_dir_path(File.dirname(target))
        target
      end

      if HTTPX_AVAILABLE && connection.is_a?(HTTPX::Session)
        response = connection.get(wayback_url)

        raise response.error if response.is_a?(HTTPX::ErrorResponse)

        code = response.status

        save_response_body = lambda do
          target_path = resolve_target_path.call(response)
          if response.respond_to?(:copy_to)
            response.copy_to(target_path)
          else
            response.body.copy_to(target_path)
          end
          target_path
        end
      else
        request = Net::HTTP::Get.new(URI(wayback_url))
        request["Connection"] = "keep-alive"
        request["User-Agent"] = "WaybackMachineDownloader/#{VERSION}"
        request["Accept-Encoding"] = "gzip, deflate"

        response = connection.request(request)
        code = response.code.to_i

        save_response_body = lambda do
          target_path = resolve_target_path.call(response)
          File.open(target_path, "wb") do |file|
            body = response.body
            if response['content-encoding'] == 'gzip' && body && !body.empty?
              begin
                gz = Zlib::GzipReader.new(StringIO.new(body))
                decompressed_body = gz.read
                gz.close
                file.write(decompressed_body)
              rescue Zlib::GzipFile::Error => e
                @logger.warn("Failure decompressing gzip file #{file_url}: #{e.message}. Writing raw body.")
                file.write(body)
              end
            else
              file.write(body) if body
            end
          end
          target_path
        end
      end

      if @all
        case code
        when 200..599
          saved_path = save_response_body.call
          if (300..399).cover?(code)
            @logger.info("Saved redirect page for #{file_url} (status #{code}).")
          elsif (400..599).cover?(code)
            @logger.info("Saved error page for #{file_url} (status #{code}).")
          end
          return [:saved, saved_path]
        else
          # for any other response type when --all is true, treat as an error to be retried or failed
          raise "Unhandled HTTP response: #{code}"
        end
      else # not @all (our default behavior)
        if (200..299).cover?(code)
          saved_path = save_response_body.call
          return [:saved, saved_path]
        elsif (300..399).cover?(code)
          raise "Too many redirects for #{file_url}" if redirect_count >= 5
          location = if HTTPX_AVAILABLE && connection.is_a?(HTTPX::Session)
                       response.headers['location']
                     else
                       response['location']
                     end
          @logger.warn("Redirect found for #{file_url} -> #{location}")
          redirected_source = resolve_redirect_source(file_url, location)
          return download_with_retry(
            file_path,
            redirected_source,
            file_timestamp,
            connection,
            redirect_count + 1,
            allow_ext_from_content_type: allow_ext_from_content_type
          )
        elsif code == 429
          sleep(RATE_LIMIT * 2)
          raise "Rate limited, retrying..."
        elsif code == 404
          @logger.warn("File not found, skipping: #{file_url}")
          return [:skipped_not_found, nil]
        elsif [401, 410].include?(code)
          @logger.warn("Access denied/gone (#{code}), skipping: #{file_url}")
          return [:skipped_not_found, nil]
        elsif code == 403
          raise "HTTP Error: #{code}"
        else
          raise "HTTP Error: #{code}"
        end
      end

    rescue StandardError => e
      if retries < @max_retries
        retries += 1
        @logger.warn("Retry #{retries}/#{@max_retries} for #{file_url}: #{e.message}")
        sleep(RETRY_DELAY * retries)
        retry
      else
        @failed_downloads << {url: file_url, error: e.message}
        raise e
      end
    end
  end

  def cleanup
    flush_db
    @connection_pool.shutdown

    if @failed_downloads.any?
      @logger.error("Download completed with errors.")
      @logger.error("Failed downloads summary:")
      @failed_downloads.each do |failure|
        @logger.error("  #{failure[:url]} - #{failure[:error]}")
      end
      unless @reset
         puts "State files kept due to download errors: #{cdx_path}, #{db_path}"
         return
      end
    end

    if !@keep || @reset
        puts "Cleaning up state files..." unless @keep && !@reset
        FileUtils.rm_f(cdx_path)
        FileUtils.rm_f(db_path)
    elsif @keep
        puts "Keeping state files as requested: #{cdx_path}, #{db_path}"
    end
  end
end