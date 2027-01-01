require 'minitest/autorun'
require_relative '../lib/wayback_machine_downloader'
require 'tmpdir'

class SequenceConnection
  attr_reader :paths

  def initialize(responses)
    @responses = responses.dup
    @paths = []
  end

  def request(request)
    @paths << request.path
    @responses.shift
  end
end

class TestHTTPOkResponse < Net::HTTPOK
  def initialize(body)
    super('1.1', '200', 'OK')
    @test_body = body
  end

  def body
    @test_body
  end
end

class RetryableConnection
  attr_accessor :use_ssl, :read_timeout, :open_timeout, :keep_alive_timeout, :max_retries
  attr_reader :start_count

  def start
    @start_count = (@start_count || 0) + 1
    raise Errno::ECONNREFUSED, 'connection refused' if @start_count == 1

    self
  end
end

class WaybackMachineDownloaderTest < Minitest::Test

  def setup
    @wayback_machine_downloader = WaybackMachineDownloader.new(
      base_url: 'https://www.example.com'
    )
    @wayback_machine_downloader.instance_variable_set(:@logger, Logger.new(nil))
    $stdout = StringIO.new
  end

  def teardown
    FileUtils.rm_rf(@wayback_machine_downloader.backup_path)
  end

  def test_base_url_being_set
    assert_equal 'https://www.example.com', @wayback_machine_downloader.base_url
  end

  def test_backup_name_being_set
    assert_equal 'www.example.com', @wayback_machine_downloader.backup_name
  end

  def test_backup_name_being_set_when_base_url_is_domain
    @wayback_machine_downloader.base_url = 'www.example.com'
    assert_equal 'www.example.com', @wayback_machine_downloader.backup_name
  end

  def test_file_list_curated
    assert_equal 20060711191226, @wayback_machine_downloader.get_file_list_curated["linux.htm"][:timestamp]
  end

  def test_parameters_include_redirect_statuses_by_default
    filter = @wayback_machine_downloader.send(:parameters_for_api, 0).find { |key, _| key == 'filter' }
    assert_equal 'statuscode:2..|30[12378]', filter.last
  end

  def test_parameters_include_collapse_digest_by_default
    collapse = @wayback_machine_downloader.send(:parameters_for_api, 0).find { |key, _| key == 'collapse' }
    assert_equal 'digest', collapse.last
  end

  def test_sanitizer_replaces_dot_segments_after_decoding
    sanitizer = @wayback_machine_downloader.method(:sanitize_and_prepare_id)

    sanitized = sanitizer.call('%2E%2E/file.txt', 'https://www.example.com/%2E%2E/file.txt')
    double_sanitized = sanitizer.call('%252e%252e/%252e%252e/file.txt', 'https://www.example.com/file.txt')

    refute_includes sanitized, '..'
    refute_includes double_sanitized, '..'
  end

  def test_local_path_for_file_id_rejects_paths_outside_backup
    assert_nil @wayback_machine_downloader.send(:local_path_for_file_id, '../outside.txt')
  end

  def test_download_file_skips_paths_outside_backup
    tempdir = Dir.mktmpdir
    downloader = WaybackMachineDownloader.new(
      base_url: 'https://www.example.com',
      directory: tempdir
    )
    downloader.instance_variable_set(:@logger, Logger.new(nil))

    result = downloader.send(
      :download_file,
      { file_url: 'https://www.example.com/..%2foutside.txt', file_id: '../outside.txt', timestamp: 20200101000000 },
      nil
    )

    assert_includes result.first, '(unsafe path)'
    refute File.exist?(File.join(File.dirname(tempdir), 'outside.txt'))
  ensure
    FileUtils.rm_rf(tempdir)
  end

  def test_keep_duplicates_disables_collapse_digest
    keep_duplicates_downloader = WaybackMachineDownloader.new(
      base_url: 'https://www.example.com',
      keep_duplicates: true
    )
    keep_duplicates_downloader.instance_variable_set(:@logger, Logger.new(nil))

    collapse = keep_duplicates_downloader.send(:parameters_for_api, 0).find { |key, _| key == 'collapse' }
    assert_nil collapse
  ensure
    FileUtils.rm_rf(keep_duplicates_downloader.backup_path) if keep_duplicates_downloader
  end

  def test_redirect_source_resolution
    assert_equal 'http://www.example.com/new-path',
      @wayback_machine_downloader.send(:resolve_redirect_source, 'http://www.example.com/index.php', '/new-path')

    archived_url = 'https://web.archive.org/web/20200101000000id_/http://www.example.com/new-path'
    assert_equal archived_url,
      @wayback_machine_downloader.send(:resolve_redirect_source, 'http://www.example.com/index.php', archived_url)
  end

  def test_download_with_retry_follows_relative_redirects
    tempdir = Dir.mktmpdir
    @wayback_machine_downloader = WaybackMachineDownloader.new(
      base_url: 'https://www.example.com',
      directory: tempdir
    )
    @wayback_machine_downloader.instance_variable_set(:@logger, Logger.new(nil))

    redirect_response = Net::HTTPFound.new('1.1', '302', 'Found')
    redirect_response['location'] = '/new-path'

    success_response = TestHTTPOkResponse.new('redirected content')

    connection = SequenceConnection.new([redirect_response, success_response])
    file_path = File.join(tempdir, 'redirect-test.html')

    result = @wayback_machine_downloader.send(
      :download_with_retry,
      file_path,
      'http://www.example.com/index.php',
      20200101000000,
      connection
    )

    assert_equal :saved, result.first
    assert_equal 2, connection.paths.length
    assert_includes connection.paths[0], '/web/20200101000000id_/http://www.example.com/index.php'
    assert_includes connection.paths[1], '/web/20200101000000id_/http://www.example.com/new-path'
    assert File.exist?(file_path)
    assert_equal 'redirected content', File.read(file_path)
  ensure
    FileUtils.rm_rf(tempdir)
  end

  def test_download_with_retry_retries_forbidden_responses
    tempdir = Dir.mktmpdir
    @wayback_machine_downloader.define_singleton_method(:sleep) { |_duration| }

    forbidden_response = Net::HTTPForbidden.new('1.1', '403', 'Forbidden')
    success_response = TestHTTPOkResponse.new('retried content')
    connection = SequenceConnection.new([forbidden_response, success_response])
    file_path = File.join(tempdir, 'retry-forbidden.html')

    result = @wayback_machine_downloader.send(
      :download_with_retry,
      file_path,
      'http://www.example.com/retry-forbidden.html',
      20200101000000,
      connection
    )

    assert_equal :saved, result.first
    assert_equal 2, connection.paths.length
    assert_equal 'retried content', File.read(file_path)
  ensure
    FileUtils.rm_rf(tempdir)
  end

  def test_connection_pool_restores_slot_when_connection_creation_fails
    pool = ConnectionPool.new(1)
    connection = Object.new
    connection.define_singleton_method(:started?) { true }
    connection.define_singleton_method(:finish) {}
    attempts = 0
    pool.define_singleton_method(:create_connection) do
      attempts += 1
      raise Errno::ECONNREFUSED, 'connection refused' if attempts == 1

      connection
    end

    assert_raises(Errno::ECONNREFUSED) { pool.with_connection {} }
    assert_same connection, pool.with_connection { |http| http }
  ensure
    pool&.shutdown
  end

  def test_connection_creation_retries_connection_refused
    pool = ConnectionPool.new(1)
    pool.define_singleton_method(:sleep) { |_duration| }
    connection = RetryableConnection.new
    httpx_available = Object.send(:remove_const, :HTTPX_AVAILABLE)
    Object.const_set(:HTTPX_AVAILABLE, false)
    original_new = Net::HTTP.method(:new)
    Net::HTTP.define_singleton_method(:new) { |*| connection }

    assert_same connection, pool.send(:create_connection)
    assert_equal 2, connection.start_count
  ensure
    Net::HTTP.define_singleton_method(:new, original_new) if original_new
    Object.send(:remove_const, :HTTPX_AVAILABLE)
    Object.const_set(:HTTPX_AVAILABLE, httpx_available) unless httpx_available.nil?
    pool&.shutdown
  end

  def test_file_list_by_timestamp
    file_expected = {
      file_url: "http://www.onlyfreegames.net:80/strat.html",
      timestamp: 20060111084756,
      file_id: "strat.html"
    }
    assert_equal file_expected, @wayback_machine_downloader.get_file_list_by_timestamp[-2]
  end

  def test_without_exact_url
    @wayback_machine_downloader.exact_url = false
    assert @wayback_machine_downloader.get_file_list_curated.size > 1
  end

  def test_exact_url
    @wayback_machine_downloader.exact_url = true
    assert_equal 1, @wayback_machine_downloader.get_file_list_curated.size
  end

  def test_file_list_only_filter_without_matches
    @wayback_machine_downloader.only_filter = 'abc123'
    assert_equal 0, @wayback_machine_downloader.get_file_list_curated.size
  end

  def test_file_list_only_filter_with_1_match
    @wayback_machine_downloader.only_filter = 'menu.html'
    assert_equal 1, @wayback_machine_downloader.get_file_list_curated.size
  end

  def test_file_list_only_filter_with_a_regex
    @wayback_machine_downloader.only_filter = '/\.(gif|je?pg|bmp)$/i'
    assert_equal 37, @wayback_machine_downloader.get_file_list_curated.size
  end

  def test_file_list_exclude_filter_without_matches
    @wayback_machine_downloader.exclude_filter = 'abc123'
    assert_equal 68, @wayback_machine_downloader.get_file_list_curated.size
  end

  def test_file_list_exclude_filter_with_1_match
    @wayback_machine_downloader.exclude_filter = 'menu.html'
    assert_equal 67, @wayback_machine_downloader.get_file_list_curated.size
  end

  def test_file_list_exclude_filter_with_a_regex
    @wayback_machine_downloader.exclude_filter = '/\.(gif|je?pg|bmp)$/i'
    assert_equal 31, @wayback_machine_downloader.get_file_list_curated.size
  end

  def test_file_download
    @wayback_machine_downloader.download_files
    linux_page = open 'websites/www.onlyfreegames.net/linux.htm'
    assert_includes linux_page.read, "Linux Games"
  end

  def test_all_timestamps_being_respected
    @wayback_machine_downloader.all_timestamps = true
    assert_equal 68, @wayback_machine_downloader.get_file_list_curated.size
  end

  def test_from_timestamp_being_respected
    @wayback_machine_downloader.from_timestamp = 20050716231334
    file_url = @wayback_machine_downloader.get_file_list_curated["linux.htm"][:file_url]
    assert_equal "http://www.onlyfreegames.net:80/linux.htm", file_url
  end

  def test_to_timestamp_being_respected
    @wayback_machine_downloader.to_timestamp = 20050716231334
    assert_nil @wayback_machine_downloader.get_file_list_curated["linux.htm"]
  end

  def test_all_get_file_list_curated_size
    @wayback_machine_downloader.all = true
    assert_equal 69, @wayback_machine_downloader.get_file_list_curated.size
  end

  # Testing encoding conflicts needs a different base_url
  def test_nonascii_suburls_download
    @wayback_machine_downloader = WaybackMachineDownloader.new(
      base_url: 'https://en.wikipedia.org/wiki/%C3%84')
    # Once just for the downloading...
    @wayback_machine_downloader.download_files
  end

  def test_nonascii_suburls_already_present
    @wayback_machine_downloader = WaybackMachineDownloader.new(
      base_url: 'https://en.wikipedia.org/wiki/%C3%84')
    # ... twice to test the "is already present" case
    @wayback_machine_downloader.download_files
    @wayback_machine_downloader.download_files
  end

  def test_local_rewrite_root_absolute_urls_from_nested_path
    tempdir = Dir.mktmpdir
    downloader = WaybackMachineDownloader.new(
      base_url: 'https://www.example.com',
      directory: tempdir
    )
    downloader.instance_variable_set(:@logger, Logger.new(nil))

    file_path = File.join(tempdir, 'foo', 'bar', 'index.html')
    FileUtils.mkdir_p(File.dirname(file_path))
    File.write(
      file_path,
      '<img src="/baz/bat/blah.png"><style>body{background:url("/img/bg.png")}</style>'
    )

    downloader.rewrite_urls_to_relative(file_path)
    rewritten = File.read(file_path)

    assert_includes rewritten, 'src="../../baz/bat/blah.png"'
    assert_includes rewritten, 'url("../../img/bg.png")'
  ensure
    FileUtils.rm_rf(tempdir)
  end

  def test_local_rewrite_root_absolute_urls_from_site_root_file
    tempdir = Dir.mktmpdir
    downloader = WaybackMachineDownloader.new(
      base_url: 'https://www.example.com',
      directory: tempdir
    )
    downloader.instance_variable_set(:@logger, Logger.new(nil))

    file_path = File.join(tempdir, 'index.html')
    File.write(file_path, '<img src="/baz/bat/blah.png">')

    downloader.rewrite_urls_to_relative(file_path)
    rewritten = File.read(file_path)

    assert_includes rewritten, 'src="./baz/bat/blah.png"'
  ensure
    FileUtils.rm_rf(tempdir)
  end

  def test_local_rewrite_preserves_spaces_inside_html_url_attributes
    tempdir = Dir.mktmpdir
    downloader = WaybackMachineDownloader.new(
      base_url: 'https://www.example.com',
      directory: tempdir
    )
    downloader.instance_variable_set(:@logger, Logger.new(nil))

    file_path = File.join(tempdir, 'index.html')
    File.write(file_path, '<a href=" https://www.example.com/about/ ">About</a>')

    downloader.rewrite_urls_to_relative(file_path)

    assert_equal '<a href=" ./about/index.html ">About</a>', File.read(file_path)
  ensure
    FileUtils.rm_rf(tempdir)
  end

end
