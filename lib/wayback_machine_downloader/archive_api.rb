# encoding: UTF-8

require 'json'
require 'uri'
require 'time'
require 'thread'
require 'zlib'
require 'stringio'

module ArchiveAPI
  DEFAULT_RATE_LIMIT_COOLDOWN = 30.0
  DEFAULT_CDX_INTERVAL = 2.5 # 24 req/min
  MAX_RETRY_DELAY = 120.0    # cap exponential backoff so large --retry values don't hang forever
  MAX_RETRY_AFTER = 300.0    # cap server-supplied Retry-After against bogus/extreme values
  MAX_EXPONENT = 10          # to prevent overflow
  MAX_BODY_SNIPPET = 160

  class RateLimitError < StandardError
    attr_reader :retry_after, :status_code

    def initialize(message, retry_after = nil, status_code: 429)
      super(message)
      @retry_after = retry_after
      @status_code = status_code
    end
  end

  @cdx_mutex = Mutex.new
  @cdx_cv = ConditionVariable.new
  @next_allowed_cdx_at = 0.0
  @cdx_interval = DEFAULT_CDX_INTERVAL

  class << self
    attr_accessor :cdx_interval

    # pace CDX requests across threads to avoid exceeding the shared rate limit
    def pace_cdx_request
      @cdx_mutex.synchronize do
        loop do
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if now < @next_allowed_cdx_at
            wait_time = @next_allowed_cdx_at - now
            @cdx_cv.wait(@cdx_mutex, wait_time)
          else
            interval = @cdx_interval || DEFAULT_CDX_INTERVAL
            @next_allowed_cdx_at = now + interval
            return
          end
        end
      end
    end

    # extend the global cooldown period for CDX requests (e.g., after 429 or 503)
    def extend_cdx_cooldown(seconds)
      seconds = seconds.to_f
      return if seconds <= 0

      @cdx_mutex.synchronize do
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        candidate = now + seconds
        @next_allowed_cdx_at = candidate if candidate > @next_allowed_cdx_at
        @cdx_cv.broadcast
      end
    end

    def reset_cdx_limiter
      @cdx_mutex.synchronize do
        @next_allowed_cdx_at = 0.0
        @cdx_cv.broadcast
      end
    end
  end

  def get_raw_list_from_api(url, page_index, http, exact: false)
    # Automatically append /* or set matchType=prefix for non-exact queries
    # This is a workaround. See: https://github.com/StrawberryMaster/wayback-machine-downloader/issues/6
    normalized_url = url.to_s.strip
    
    # strip protocol for CDX query
    clean_url = normalized_url.sub(%r{\Ahttps?://}i, '')
    # ensure wildcard/matchType for domain-wide crawling
    match_type = nil

    unless @exact_url || exact || clean_url.include?('*') || clean_url.include?('?')
      if clean_url.end_with?('/')
        clean_url = "#{clean_url}*"
      elsif !clean_url.include?('/')
        match_type = "prefix"
      else
        clean_url = "#{clean_url}/*"
      end
    end

    request_url = URI("https://web.archive.org/cdx/search/cdx")
    params = [["output", "json"], ["url", clean_url]] + parameters_for_api(page_index)
    params << ["matchType", match_type] if match_type
    request_url.query = URI.encode_www_form(params)

    retries = 0
    max_retries = (@max_retries || 3)
    base_delay = 2

    begin
      # acquire slot from the process-wide proactive pacer before sending request
      ArchiveAPI.pace_cdx_request

      if defined?(HTTPX_AVAILABLE) && HTTPX_AVAILABLE && http.is_a?(HTTPX::Session)
        response = http.get(request_url)
        raise response.error if response.is_a?(HTTPX::ErrorResponse)

        code = response.status
        body = response.body.to_s.strip
        reason = ''
      else
        version = defined?(WaybackMachineDownloader::VERSION) ? WaybackMachineDownloader::VERSION : '2.5.2'
        request = Net::HTTP::Get.new(request_url)
        request["User-Agent"] = "WaybackMachineDownloader/#{version}"
        request["Connection"] = "keep-alive"
        request["Accept-Encoding"] = "gzip, deflate"
        response = http.request(request)
        code = response.code.to_i
        body = decompress_body(response)
        reason = response.respond_to?(:message) ? response.message.to_s : ''
      end

      case code
      when 200
        return [] if body.empty?
        begin
          json = JSON.parse(body)
          # strip header row if present
          json.shift if json.first == ["timestamp", "original"]
          json
        rescue JSON::ParserError => e
          raise "Malformed JSON response: #{e.message}"
        end
      when 400
        # CDX API occasionally returns 400 when page index exceeds total available pages (that is, end of pagination)
        return []
      when 401, 403, 404
        snippet = body_snippet(body)
        msg = "CDX access denied/not found (#{code}) for #{url}"
        msg += " (#{snippet})" unless snippet.empty?
        warn msg
        return []
      when 429
        retry_after = retry_after_seconds(response)
        snippet = body_snippet(body)
        msg = "Server error 429: #{reason.empty? ? 'Too Many Requests' : reason}"
        msg += " (#{snippet})" unless snippet.empty?
        raise RateLimitError.new(msg, retry_after, status_code: 429)
      when 503
        retry_after = retry_after_seconds(response)
        snippet = body_snippet(body)
        msg = "Server error 503: #{reason.empty? ? 'Service Unavailable' : reason}"
        msg += " (#{snippet})" unless snippet.empty?
        raise RateLimitError.new(msg, retry_after, status_code: 503)
      when 500, 502, 504
        snippet = body_snippet(body)
        msg = "Server error #{code}: #{reason}"
        msg += " (#{snippet})" unless snippet.empty?
        raise msg
      else
        snippet = body_snippet(body)
        msg = "Unexpected API response #{code} for #{url}"
        msg += " (#{snippet})" unless snippet.empty?
        raise msg
      end
    rescue Net::ReadTimeout, Net::OpenTimeout, StandardError => e
      if retries < max_retries
        retries += 1
        jitter = rand(0.0..1.0)
        exp = [retries - 1, MAX_EXPONENT].min
        backoff = [base_delay * (2 ** exp), MAX_RETRY_DELAY].min

        if e.is_a?(RateLimitError)
          fallback = e.status_code == 429 ? [DEFAULT_RATE_LIMIT_COOLDOWN, backoff].max : backoff
          cooldown = if e.retry_after && e.retry_after > 0
                       [e.retry_after, MAX_RETRY_AFTER].min
                     else
                       [fallback, MAX_RETRY_DELAY].min + jitter
                     end

          ArchiveAPI.extend_cdx_cooldown(cooldown)
          label = e.status_code == 429 ? "rate limited (429)" : "unavailable (503)"
          warn "Wayback CDX API #{label} for #{url}: #{e.message}. " \
               "Pausing CDX requests for #{cooldown.round(2)}s " \
               "(attempt #{retries}/#{max_retries})..."
        else
          sleep_time = backoff + jitter
          warn "Error talking to Wayback CDX API (#{e.class}: #{e.message}) for #{url}. " \
               "Retrying in #{sleep_time.round(2)}s (attempt #{retries}/#{max_retries})..."
          sleep(sleep_time)
        end

        retry
      else
        warn "Giving up on Wayback CDX API for #{url} after #{max_retries} attempts. (Last error: #{e.message})"
        raise
      end
    end
  end

  def parameters_for_api(page_index)
    parameters = [["fl", "timestamp,original"]]
    parameters.push(["collapse", "digest"]) unless @keep_duplicates || @all_timestamps
    parameters.push(["filter", "statuscode:2..|30[12378]"]) unless @all
    parameters.push(["from", @from_timestamp.to_s]) if @from_timestamp && @from_timestamp != 0
    parameters.push(["to", @to_timestamp.to_s]) if @to_timestamp && @to_timestamp != 0
    parameters.push(["page", page_index.to_s]) if page_index && page_index > 0
    parameters
  end

  private

  def retry_after_seconds(response)
    raw = if defined?(HTTPX_AVAILABLE) && HTTPX_AVAILABLE && defined?(HTTPX::Response) && response.is_a?(HTTPX::Response)
            response.headers['retry-after']
          elsif response.respond_to?(:[])
            response['Retry-After'] || response['retry-after']
          end

    value = Array(raw).first.to_s.strip
    return nil if value.empty?
    return value.to_f if value.match?(/\A\d+(?:\.\d+)?\z/)

    delay = Time.httpdate(value) - Time.now
    delay.positive? ? delay : 0.0
  rescue ArgumentError
    nil
  end

  def decompress_body(response)
    body = response.body.to_s
    return body if body.empty?

    encoding = response['content-encoding'].to_s.downcase.strip
    decoded = case encoding
              when 'gzip'
                Zlib::GzipReader.new(StringIO.new(body)).read rescue body
              when 'deflate'
                Zlib::Inflate.inflate(body) rescue body
              else
                body
              end

    decoded.strip
  end

  def body_snippet(body, max_len: MAX_BODY_SNIPPET)
    return "" if body.nil? || body.empty?
    cleaned = body.to_s.dup.force_encoding(Encoding::UTF_8).scrub
    cleaned = cleaned.gsub(/<[^>]+>/, ' ').gsub(/\s+/, ' ').strip
    cleaned.length > max_len ? "#{cleaned[0, max_len]}..." : cleaned
  end
end