# frozen_string_literal: true

# ─── Coverage (must start before loading main.rb) ─────────────────────────────
unless defined?(Coverage) && Coverage.running?
  require 'coverage'
  Coverage.start
end

# ─── Dependencies ─────────────────────────────────────────────────────────────
require 'rspec'
require 'rspec/core/formatters/base_formatter'
require 'open3'
require 'fileutils'
require 'tmpdir'
require 'stringio'

MAIN_RB      = File.expand_path('../main.rb', __dir__)
PROJECT_ROOT = File.dirname(MAIN_RB)

require MAIN_RB

# main.rb guards `require 'colored'`; when the gem is not installed locally,
# provide no-op color helpers so the color calls in main.rb still work.
COLOR_METHODS = %i[red green yellow blue].freeze
unless COLOR_METHODS.all? { |m| ''.respond_to?(m) }
  class String
    COLOR_METHODS.each { |m| define_method(m) { self } unless method_defined?(m) }
  end
end

# ─── Custom Formatter ─────────────────────────────────────────────────────────
class ReadableFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register(
    self,
    :example_group_started,
    :example_group_finished,
    :example_passed,
    :example_failed,
    :example_pending,
    :dump_summary
  )

  PASS  = "\e[32;1m[ PASS ]\e[0m"
  FAIL  = "\e[31;1m[ FAIL ]\e[0m"
  ERROR = "\e[31;1m[ERROR ]\e[0m"
  SKIP  = "\e[33;1m[ SKIP ]\e[0m"

  DIVIDER     = "\e[90m#{'─' * 72}\e[0m"
  DIVIDER_FAT = "\e[90m#{'═' * 72}\e[0m"

  def initialize(output)
    super
    @depth    = 0
    @failures = []
    @counts   = { passed: 0, failed: 0, pending: 0 }
  end

  # Top-level describe groups cycle through distinct colors
  GROUP_COLORS = [
    "\e[34;1m",  # bold blue
    "\e[35;1m",  # bold magenta
    "\e[36;1m",  # bold cyan
    "\e[33;1m",  # bold yellow
  ].freeze

  def example_group_started(notification)
    group = notification.group
    if group.parent_groups.size <= 1
      output.puts if @depth.zero?
      color = GROUP_COLORS[@depth % GROUP_COLORS.size]
      output.puts "  #{color}#{group.description}\e[0m"
    else
      output.puts "    #{'  ' * (@depth - 1)}\e[90m▸ \e[0m\e[37m#{group.description}\e[0m"
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1 if @depth > 0
  end

  def example_passed(notification)
    @counts[:passed] += 1
    print_example(PASS, notification.example)
  end

  def example_failed(notification)
    @counts[:failed] += 1
    ex    = notification.example
    exc   = ex.execution_result.exception
    badge = exc.is_a?(RSpec::Expectations::ExpectationNotMetError) ? FAIL : ERROR
    print_example(badge, ex)
    @failures << notification
  end

  def example_pending(notification)
    @counts[:pending] += 1
    ex = notification.example
    output.puts "    #{'  ' * [0, @depth - 1].max}#{SKIP}  #{ex.description}"
  end

  def dump_summary(notification)
    output.puts
    output.puts DIVIDER_FAT

    unless @failures.empty?
      output.puts "\n  \e[1;31mFailures:\e[0m\n"
      @failures.each_with_index do |n, i|
        ex  = n.example
        exc = ex.execution_result.exception
        output.puts "  \e[1m#{i + 1}) #{ex.full_description}\e[0m"
        exc.message.lines.first(6).each do |line|
          output.puts "     \e[31m#{line.rstrip}\e[0m"
        end
        output.puts "     \e[90m# #{ex.location}\e[0m"
        output.puts
      end
      output.puts DIVIDER
    end

    t   = notification.examples.size
    p   = @counts[:passed]
    f   = @counts[:failed]
    s   = @counts[:pending]
    sec = format('%.3fs', notification.duration)

    parts = ["\e[32m#{p} passed\e[0m"]
    parts << "\e[31m#{f} failed\e[0m"  if f > 0
    parts << "\e[33m#{s} pending\e[0m" if s > 0

    overall = f.zero? ? "\e[32;1m✔  All #{t} tests passed\e[0m" : "\e[31;1m✖  #{f} of #{t} tests failed\e[0m"
    output.puts "\n  #{overall}"
    output.puts "  #{parts.join('  |  ')}  \e[90m(#{sec})\e[0m"
    output.puts DIVIDER_FAT
  end

  private

  def print_example(badge, example)
    indent = '  ' * [0, @depth - 1].max
    time   = format('%.3fs', example.execution_result.run_time)
    output.puts "    #{indent}#{badge}  #{example.description}  \e[90m(#{time})\e[0m"
  end
end

# ─── Helpers ──────────────────────────────────────────────────────────────────

GLOBALS = %i[
  $username $password $plan_id $company_id $ac_max_failure_percentage
  $env_file_path $output_dir $each_api_max_retry_count $end_time
  $ent_base_url $uploaded_app_id $app_os $check_api_time_period
].freeze

# Build a real Net::HTTPResponse subclass instance with a preloaded body, so
# `case res when Net::HTTPSuccess` in main.rb matches as in production.
def http_response(klass, code, body)
  res = klass.new('1.1', code.to_s, 'message')
  res.instance_variable_set(:@body, body)
  res.instance_variable_set(:@read, true)
  res
end

def ok(body)            = http_response(Net::HTTPOK, 200, body.is_a?(String) ? body : body.to_json)
def unauthorized(body)  = http_response(Net::HTTPUnauthorized, 401, body.to_json)
def bad_request(body)   = http_response(Net::HTTPBadRequest, 400, body.to_json)
def server_error(body)  = http_response(Net::HTTPInternalServerError, 500, body.to_json)

# Set the globals main.rb normally assigns inside its `__FILE__` guard.
def configure_globals(overrides = {})
  {
    '$username' => 'user',
    '$password' => 'pass',
    '$plan_id' => '42',
    '$company_id' => '7',
    '$ac_max_failure_percentage' => 0,
    '$env_file_path' => nil,
    '$output_dir' => nil,
    '$each_api_max_retry_count' => 2,
    '$end_time' => DateTime.now + 1,
    '$ent_base_url' => nil,
    '$check_api_time_period' => 0
  }.merge(overrides).each { |k, v| eval("#{k} = v") } # rubocop:disable Security/Eval
end

RSpec.configure do |config|
  # Capture stdout/stderr per example (formatter output keeps the real stream).
  config.around do |example|
    saved_globals = GLOBALS.to_h { |g| [g, eval(g.to_s)] } # rubocop:disable Security/Eval
    orig_out, orig_err = $stdout, $stderr
    $stdout = StringIO.new
    $stderr = StringIO.new
    begin
      example.run
    ensure
      $stdout, $stderr = orig_out, orig_err
      saved_globals.each { |g, v| eval("#{g} = v") } # rubocop:disable Security/Eval
    end
  end

  # Safety net: no test may perform a real network call.
  config.before do
    allow(Net::HTTP).to receive(:start).and_raise('Real network access is not allowed in tests')
    allow(self).to receive(:sleep)
  end
end

def captured_output
  $stdout.string + $stderr.string
end

# ─── Tests ────────────────────────────────────────────────────────────────────

RSpec.describe 'main.rb loading' do
  it 'is requireable without running the pipeline or reading ENV' do
    expect(defined?(login)).to eq('method')
    expect($username).to be_nil
    expect($end_time).to be_nil
  end

  it 'keeps the static configuration at top level' do
    expect(MINUTES_IN_A_DAY).to eq(1440)
    expect($cloud_base_url).to eq('https://testinium.io/')
  end

  it 'aborts with the first missing required input when executed as a script' do
    Dir.mktmpdir do |dir|
      # Stub color helpers in the child only if `colored` is not installed.
      shim = File.join(dir, 'color_shim.rb')
      File.write(shim, "class String; %i[red green yellow blue].each { |m| define_method(m) { self } unless method_defined?(m) }; end\n")
      env = %w[AC_TESTINIUM_USERNAME AC_TESTINIUM_PASSWORD AC_TESTINIUM_PLAN_ID AC_ENV_FILE_PATH
               AC_OUTPUT_DIR AC_TESTINIUM_MAX_API_RETRY_COUNT AC_TESTINIUM_TIMEOUT].to_h { |k| [k, nil] }
      _out, err, status = Open3.capture3(env, RbConfig.ruby, '-r', shim, MAIN_RB, chdir: dir)
      expect(status.exitstatus).to eq(1)
      expect(err).to include('Missing AC_TESTINIUM_USERNAME.')
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#env_has_key' do
  around do |example|
    old = ENV['_TEST_VAR']
    example.run
  ensure
    ENV['_TEST_VAR'] = old
  end

  it 'returns the value when the key is set' do
    ENV['_TEST_VAR'] = 'value'
    expect(env_has_key('_TEST_VAR')).to eq('value')
  end

  it 'aborts when the key is missing' do
    ENV.delete('_TEST_VAR')
    expect { env_has_key('_TEST_VAR') }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
    expect(captured_output).to include('Missing _TEST_VAR.')
  end

  it 'aborts when the value is empty' do
    ENV['_TEST_VAR'] = ''
    expect { env_has_key('_TEST_VAR') }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#get_env_variable' do
  around do |example|
    old = ENV['_TEST_VAR']
    example.run
  ensure
    ENV['_TEST_VAR'] = old
  end

  it 'returns the value when the key is set' do
    ENV['_TEST_VAR'] = 'hello'
    expect(get_env_variable('_TEST_VAR')).to eq('hello')
  end

  it 'returns nil when the key is missing' do
    ENV.delete('_TEST_VAR')
    expect(get_env_variable('_TEST_VAR')).to be_nil
  end

  it 'returns nil when the value is empty' do
    ENV['_TEST_VAR'] = ''
    expect(get_env_variable('_TEST_VAR')).to be_nil
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#get_base_url' do
  it 'uses the cloud URL when no enterprise URL is set' do
    $ent_base_url = nil
    expect(get_base_url).to eq('https://testinium.io/Testinium.RestApi/api')
  end

  it 'uses the enterprise URL when set' do
    $ent_base_url = 'https://testinium.example.com/'
    expect(get_base_url).to eq('https://testinium.example.com/Testinium.RestApi/api')
  end

  it 'raises for an invalid enterprise URL' do
    $ent_base_url = 'http://bad host/'
    expect { get_base_url }.to raise_error(URI::InvalidURIError)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#get_parsed_response' do
  it 'parses JSON with symbolized keys' do
    expect(get_parsed_response('{"a":{"b":1}}')).to eq(a: { b: 1 })
  end

  it 'aborts on nil input' do
    expect { get_parsed_response(nil) }.to raise_error(SystemExit)
    expect(captured_output).to include('JSON expected but received')
  end

  it 'aborts on empty input' do
    expect { get_parsed_response('') }.to raise_error(SystemExit)
  end

  it 'aborts on invalid JSON' do
    expect { get_parsed_response('<html>') }.to raise_error(SystemExit)
    expect(captured_output).to include('<html>')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#calc_percent' do
  it 'returns the percentage' do
    expect(calc_percent(1, 4)).to eq(25.0)
  end

  it 'returns 0 when the denominator is 0' do
    expect(calc_percent(5, 0)).to eq(0)
  end

  it 'aborts when the denominator is negative' do
    expect { calc_percent(1, -1) }.to raise_error(SystemExit)
    expect(captured_output).to include('Invalid numerator or denominator numbers')
  end

  it 'raises when the denominator is nil' do
    expect { calc_percent(1, nil) }.to raise_error(NoMethodError)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#check_timeout' do
  it 'does nothing before the deadline' do
    $end_time = DateTime.now + 1
    expect { check_timeout }.not_to raise_error
  end

  it 'aborts after the deadline' do
    $end_time = DateTime.now - 1
    expect { check_timeout }.to raise_error(SystemExit)
    expect(captured_output).to include('Timeout exceeded!')
  end

  it 'raises when the deadline is not configured' do
    $end_time = nil
    expect { check_timeout }.to raise_error(StandardError)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#retry_request' do
  before { $end_time = DateTime.now + 1 }

  it 'returns from the caller as soon as the block returns' do
    calls = []
    result = lambda do
      retry_request(3) do |count|
        calls << count
        return :done if count == 2
      end
    end.call
    expect(result).to eq(:done)
    expect(calls).to eq([1, 2])
  end

  it 'aborts after max retries' do
    calls = 0
    expect { retry_request(3) { calls += 1 } }.to raise_error(SystemExit)
    expect(calls).to eq(3)
    expect(captured_output).to include('Max retries exceeded.')
  end

  it 'aborts immediately with zero retries' do
    expect { retry_request(0) { raise 'should not run' } }.to raise_error(SystemExit)
  end

  it 'aborts when the timeout is exceeded before an attempt' do
    $end_time = DateTime.now - 1
    expect { retry_request(3) { raise 'should not run' } }.to raise_error(SystemExit)
    expect(captured_output).to include('Timeout exceeded!')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#send_request' do
  let(:http) { double('http') }
  let(:headers) { { 'Authorization' => 'Bearer t' } }

  before do
    $ent_base_url = nil
    allow(Net::HTTP).to receive(:start).and_yield(http)
    allow(http).to receive(:request) { |req| req }
  end

  it 'sends a GET request over SSL' do
    expect(Net::HTTP).to receive(:start).with('api.example.com', 443, use_ssl: true).and_yield(http)
    req = send_request('get', 'https://api.example.com/x?y=1', headers)
    expect(req).to be_a(Net::HTTP::Get)
    expect(req.path).to eq('/x?y=1')
    expect(req['Authorization']).to eq('Bearer t')
  end

  it 'sends form data for POST' do
    req = send_request('POST', 'https://api.example.com/token', headers, { 'a' => '1', 'b' => '2' })
    expect(req).to be_a(Net::HTTP::Post)
    expect(req.body).to eq('a=1&b=2')
  end

  it 'sends a POST without body' do
    req = send_request('POST', 'https://api.example.com/token', headers)
    expect(req.body).to be_nil
  end

  it 'sends JSON for PUT' do
    req = send_request('PUT', 'https://api.example.com/x', headers, { k: 'v' })
    expect(req).to be_a(Net::HTTP::Put)
    expect(req.body).to eq('{"k":"v"}')
  end

  it 'sends a PUT without body' do
    req = send_request('PUT', 'https://api.example.com/x', headers)
    expect(req.body).to be_nil
  end

  it 'disables SSL when the enterprise URL is plain http' do
    $ent_base_url = 'http://testinium.local/'
    expect(Net::HTTP).to receive(:start).with('testinium.local', 80, use_ssl: false).and_yield(http)
    send_request('GET', 'http://testinium.local/x', headers)
  end

  it 'raises for an unsupported HTTP method' do
    expect { send_request('DELETE', 'https://api.example.com/x', headers) }
      .to raise_error(RuntimeError, 'Unsupported HTTP method: DELETE')
  end

  it 'raises for a nil method' do
    expect { send_request(nil, 'https://api.example.com/x', headers) }.to raise_error(NoMethodError)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#handle_api_response' do
  it 'returns the parsed body on success' do
    expect(handle_api_response(ok({ a: 1 }), 'logging')).to eq(a: 1)
    expect(captured_output).to include('Logging successful.')
  end

  it 'returns nil on success when parsing is disabled' do
    expect(handle_api_response(ok('not json'), 'logging', false)).to be_nil
  end

  it 'returns nil and prints the description on 401' do
    expect(handle_api_response(unauthorized({ error_description: 'bad creds' }), 'logging')).to be_nil
    expect(captured_output).to include('Authorization error while logging: bad creds')
  end

  it 'returns nil and prints the message on 4xx' do
    expect(handle_api_response(bad_request({ message: 'oops' }), 'starting')).to be_nil
    expect(captured_output).to include('Client error while starting: oops')
  end

  it 'returns nil and prints the body on other errors' do
    expect(handle_api_response(server_error({ x: 1 }), 'starting')).to be_nil
    expect(captured_output).to include('Unexpected error while starting')
  end

  it 'raises for a nil response' do
    expect { handle_api_response(nil, 'starting') }.to raise_error(NoMethodError)
  end

  it 'aborts when a successful body is not JSON' do
    expect { handle_api_response(ok('<html>'), 'logging') }.to raise_error(SystemExit)
  end

  it 'aborts when an error body is not JSON' do
    res = http_response(Net::HTTPBadGateway, 502, 'gateway down')
    expect { handle_api_response(res, 'logging') }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#login' do
  before { configure_globals }

  it 'returns the access token from the cloud auth endpoint' do
    expect(self).to receive(:send_request) do |method, url, headers, body|
      expect(method).to eq('POST')
      expect(url).to eq('https://account.testinium.com/uaa/oauth/token')
      expect(headers['Authorization']).to start_with('Basic dGVzdGluaXVt')
      expect(body).to eq('grant_type' => 'password', 'username' => 'user', 'password' => 'pass')
      ok({ access_token: 'tok' })
    end
    expect(login).to eq('tok')
  end

  it 'uses the enterprise auth endpoint and token' do
    $ent_base_url = 'https://ent.example.com/'
    expect(self).to receive(:send_request) do |_m, url, headers, _b|
      expect(url).to eq('https://ent.example.com/Testinium.RestApi/oauth/token')
      expect(headers['Authorization']).to eq('Basic Y2xpZW50MTpjbGllbnQx')
      ok({ access_token: 'ent' })
    end
    expect(login).to eq('ent')
  end

  it 'retries after a failed attempt' do
    allow(self).to receive(:send_request).and_return(unauthorized({ error_description: 'x' }), ok({ access_token: 't2' }))
    expect(login).to eq('t2')
  end

  it 'returns nil when the token is missing from a successful response' do
    allow(self).to receive(:send_request).and_return(ok({}))
    expect(login).to be_nil
  end

  it 'aborts when every attempt fails' do
    allow(self).to receive(:send_request).and_return(unauthorized({ error_description: 'bad' }))
    expect { login }.to raise_error(SystemExit)
    expect(captured_output).to include('Max retries exceeded.')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#check_status' do
  before { configure_globals }

  it 'returns when the plan is not running' do
    expect(self).to receive(:send_request) do |method, url, headers|
      expect(method).to eq('GET')
      expect(url).to eq('https://testinium.io/Testinium.RestApi/api/plans/42/checkIsRunning')
      expect(headers).to include('Authorization' => 'Bearer tok', 'current-company-id' => '7')
      ok({ running: false })
    end
    expect(check_status('tok')).to be_nil
    expect(captured_output).to include('Plan is not running.')
  end

  it 'waits and polls again while the plan is running' do
    $each_api_max_retry_count = 3
    allow(self).to receive(:send_request).and_return(ok({ running: true }), ok({ running: false }))
    expect(self).to receive(:sleep).with(0).once
    check_status('tok')
    expect(captured_output).to include('Plan is still running...')
  end

  it 'retries without sleeping after an API error' do
    allow(self).to receive(:send_request).and_return(server_error({}), ok({ running: false }))
    expect(self).not_to receive(:sleep)
    check_status('tok')
  end

  it 'treats an empty status as still running' do
    allow(self).to receive(:send_request).and_return(ok({}))
    expect { check_status('tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Plan is still running...')
  end

  it 'aborts when the plan keeps running past max retries' do
    allow(self).to receive(:send_request).and_return(ok({ running: true }))
    expect { check_status('tok') }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#select_app' do
  around do |example|
    old = ENV.to_h.slice('AC_TESTINIUM_UPLOADED_APP_ID', 'AC_TESTINIUM_APP_OS')
    example.run
  ensure
    %w[AC_TESTINIUM_UPLOADED_APP_ID AC_TESTINIUM_APP_OS].each { |k| ENV[k] = old[k] }
  end

  before do
    configure_globals('$ent_base_url' => 'https://ent.example.com/')
    ENV['AC_TESTINIUM_UPLOADED_APP_ID'] = '99'
    ENV['AC_TESTINIUM_APP_OS'] = 'Android'
  end

  it 'selects the uploaded app for the plan' do
    expect(self).to receive(:send_request) do |method, url, headers|
      expect(method).to eq('PUT')
      expect(url).to eq('https://ent.example.com/Testinium.RestApi/api/plans/42/setAndroidMobileApp/99')
      expect(headers['Authorization']).to eq('Bearer tok')
      ok({ id: 1 })
    end
    expect(select_app('tok')).to eq(id: 1)
  end

  it 'aborts when the uploaded app ID is missing' do
    ENV.delete('AC_TESTINIUM_UPLOADED_APP_ID')
    expect { select_app('tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Missing AC_TESTINIUM_UPLOADED_APP_ID.')
  end

  it 'aborts when the app OS is empty' do
    ENV['AC_TESTINIUM_APP_OS'] = ''
    expect { select_app('tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Missing AC_TESTINIUM_APP_OS.')
  end

  it 'aborts when every attempt fails' do
    allow(self).to receive(:send_request).and_return(bad_request({ message: 'no app' }))
    expect { select_app('tok') }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#start' do
  before { configure_globals }

  it 'returns the execution ID' do
    expect(self).to receive(:send_request) do |method, url, headers|
      expect(method).to eq('GET')
      expect(url).to eq('https://testinium.io/Testinium.RestApi/api/plans/42/run')
      expect(headers).to include('current-company-id' => '7')
      ok({ execution_id: 123 })
    end
    expect(start('tok')).to eq(123)
  end

  it 'retries when the response has no execution ID' do
    allow(self).to receive(:send_request).and_return(ok({}), ok({ execution_id: 5 }))
    expect(start('tok')).to eq(5)
    expect(captured_output).to include('Plan cannot start.')
  end

  it 'aborts when the plan never starts' do
    allow(self).to receive(:send_request).and_return(bad_request({ message: 'busy' }))
    expect { start('tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Plan cannot start.')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#get_report' do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  before do
    configure_globals('$output_dir' => @dir, '$env_file_path' => File.join(@dir, 'env'))
  end

  let(:report_path) { File.join(@dir, 'test_report_123.json') }
  let(:env_lines) { File.readlines(File.join(@dir, 'env'), chomp: true) }

  def report(summary)
    ok({ id: 123, result_summary: summary })
  end

  it 'writes the report and output variables' do
    expect(self).to receive(:send_request) do |_m, url, _h|
      expect(url).to eq('https://testinium.io/Testinium.RestApi/api/executions/123')
      report({ SUCCESS: 3, FAILURE: 1 })
    end
    expect(get_report(123, 'tok')).to be_nil
    expect(JSON.parse(File.read(report_path))['result_summary']).to eq('SUCCESS' => 3, 'FAILURE' => 1)
    expect(env_lines).to eq([
      'AC_TESTINIUM_RESULT_FAILURE_SUMMARY=1',
      'AC_TESTINIUM_RESULT_ERROR_SUMMARY=0',
      'AC_TESTINIUM_RESULT_SUCCESS_SUMMARY=3',
      "AC_TESTINIUM_TEST_REPORT=#{report_path}"
    ])
  end

  it 'uses the enterprise test executions endpoint' do
    $ent_base_url = 'https://ent.example.com/'
    expect(self).to receive(:send_request) do |_m, url, _h|
      expect(url).to eq('https://ent.example.com/Testinium.RestApi/api/testExecutions/123')
      report({ SUCCESS: 1 })
    end
    get_report(123, 'tok')
  end

  it 'defaults missing counters to 0 for an empty summary' do
    allow(self).to receive(:send_request).and_return(report({}))
    get_report(123, 'tok')
    expect(env_lines.first(3)).to all(end_with('=0'))
  end

  it 'returns nil without writing anything when the request fails' do
    allow(self).to receive(:send_request).and_return(server_error({}))
    expect(get_report(123, 'tok')).to be_nil
    expect(File).not_to exist(report_path)
  end

  it 'raises with context when result_summary is missing' do
    allow(self).to receive(:send_request).and_return(ok({ id: 123 }))
    expect { get_report(123, 'tok') }.to raise_error(RuntimeError, /execution 123 is missing 'result_summary'/)
  end

  it 'aborts when the report contains errors' do
    allow(self).to receive(:send_request).and_return(report({ ERROR: 2, SUCCESS: 1 }))
    expect { get_report(123, 'tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Test execution stopped due to errors!')
    expect(env_lines).to include('AC_TESTINIUM_RESULT_ERROR_SUMMARY=2')
  end

  it 'aborts when the failure rate reaches the limit' do
    $ac_max_failure_percentage = 50
    allow(self).to receive(:send_request).and_return(report({ FAILURE: 1, SUCCESS: 1 }))
    expect { get_report(123, 'tok') }.to raise_error(SystemExit)
    expect(captured_output).to include('Failure rate exceeded!')
  end

  it 'continues when the failure rate is within the limit' do
    $ac_max_failure_percentage = 50
    allow(self).to receive(:send_request).and_return(report({ FAILURE: 1, SUCCESS: 3 }))
    expect { get_report(123, 'tok') }.not_to raise_error
    expect(captured_output).to include('Failure rate within limits.')
  end

  it 'ignores failures when the max failure percentage is 0' do
    allow(self).to receive(:send_request).and_return(report({ FAILURE: 5 }))
    expect { get_report(123, 'tok') }.not_to raise_error
    expect(captured_output).not_to include('Failure rate')
  end
end

# ─── Coverage Report ──────────────────────────────────────────────────────────
def print_coverage_report
  return unless defined?(Coverage) && Coverage.running?

  result = begin
    Coverage.result(stop: false, clear: false)
  rescue ArgumentError
    Coverage.result
  end

  main_path = result.keys.find { |p| p && File.expand_path(p) == MAIN_RB }
  return puts("\nCoverage: main.rb not found in results") unless main_path

  data      = result[main_path]
  lines     = data.each_with_index.reject { |c, _| c.nil? }
  total     = lines.size
  covered   = lines.count { |c, _| c.to_i > 0 }
  pct       = total.positive? ? (covered * 100.0 / total).round(1) : 100.0
  uncovered = lines.select { |c, _| c.to_i == 0 }.map { |_, i| i + 1 }

  color = pct == 100 ? "\e[32;1m" : pct >= 80 ? "\e[33m" : "\e[31m"
  bar_filled = (pct / 5).round
  bar = "\e[32m" + '█' * bar_filled + "\e[90m" + '░' * (20 - bar_filled) + "\e[0m"

  puts "\n\e[90m#{'═' * 72}\e[0m"
  puts '  Coverage Report'
  puts "\e[90m#{'─' * 72}\e[0m"
  puts "  main.rb  #{bar}  #{color}#{pct}%\e[0m  (#{covered}/#{total} lines)"
  if uncovered.any? && uncovered.size <= 20
    puts "  Uncovered lines: \e[90m#{uncovered.join(', ')}\e[0m"
  elsif uncovered.any?
    puts "  Uncovered lines: \e[90m#{uncovered.first(15).join(', ')} … (+#{uncovered.size - 15} more)\e[0m"
  end
  puts "\e[90m#{'═' * 72}\e[0m"
end

# ─── Runner ───────────────────────────────────────────────────────────────────
if __FILE__ == $PROGRAM_NAME
  RSpec.configure do |config|
    config.add_formatter ReadableFormatter
    config.color        = true
    config.order        = :defined
  end

  exit_code = RSpec::Core::Runner.run(['--order', 'defined'])
  print_coverage_report
  exit exit_code
end
