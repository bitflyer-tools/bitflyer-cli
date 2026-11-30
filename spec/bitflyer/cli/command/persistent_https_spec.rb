require 'spec_helper'

describe 'Persistent exchange HTTPS' do
  let(:order_path) { '/v1/me/sendchildorder' }
  let(:positions_path) { '/v1/me/getpositions?product_code=FX_BTC_JPY' }
  let(:active_parent_orders_path) { '/v1/me/getparentorders?product_code=FX_BTC_JPY&count=100&parent_order_state=ACTIVE' }
  let(:collateral_path) { '/v1/me/getcollateral' }
  let(:acceptance) { { 'child_order_acceptance_id' => 'JRF20180101-000000-000001' } }

  before { stub_credentials }
  after { @server&.stop }

  context 'when listing open orders' do
    let(:lookup_requests) do
      [
        [1, 'GET', '/v1/me/getchildorders?product_code=FX_BTC_JPY&child_order_state=ACTIVE'],
        [1, 'GET', '/v1/me/getparentorders?product_code=FX_BTC_JPY&parent_order_state=ACTIVE']
      ]
    end

    it 'lists both order types on one TLS connection and closes it on exit' do
      start_server { [[], false] }

      expect { Bitflyer::Cli::Runner.start(%w[open_orders]) }
        .to output("Child orders\nNone.\nParent strategies\nNone.\n").to_stdout

      expect_open_order_requests
    end

    it 'reports a failed parent lookup and closes the connection without printing either table' do
      start_server do |_path, number|
        number == 1 ? [[], false] : [{ error_message: 'Permission denied' }, false, '403 Forbidden']
      end
      stub_const('ARGV', %w[open_orders])

      expect do
        expect { load File.expand_path('../../../../exe/bitflyer', __dir__) }
          .to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
      end.to output("Could not list parent orders. Permission denied\n").to_stderr.and output('').to_stdout

      expect_open_order_requests
    end

    it 'closes the connection after an empty child lookup response' do
      start_server { ['', false, '503 Service Unavailable'] }

      expect { OpenOrdersCommand.new.run }.to raise_error(
        OpenOrdersCommand::LookupFailed, 'Could not list child orders. Empty HTTP response body (status 503)'
      )

      expect(closed_connection).to eq(1)
      expect(@server.requests.map { |id, method, path| [id, method, path] }).to eq(lookup_requests.take(1))
    end

    def expect_open_order_requests
      expect(closed_connection).to eq(1)
      expect(@server.requests.map { |id, method, path| [id, method, path] }).to eq(lookup_requests)
      expect_signed_requests
    end
  end

  it 'sends signed TWAP slices on one TLS connection and closes it on exit' do
    start_server { [acceptance, false] }
    command = OrderByTWAPCommand.new
    now = Time.now
    allow(Time).to receive(:now).and_return(now, now + 1, now + 2)

    expect { run_twap(command, 3) }.to output(/3 accepted, 0 rejected/).to_stdout

    expect(closed_connection).to eq(1)
    expect(@server.requests.map { |id, method, path| [id, method, path] }).to eq([[1, 'POST', order_path]] * 3)
    expect(@server.requests.map { |request| request[3].fetch('access-timestamp') })
      .to eq(3.times.map { |offset| (now.to_i + offset).to_s })
    expect_signed_requests
  end

  it 'reconnects for the next TWAP slice when the server closes the connection' do
    start_server { |_path, number| [acceptance, number == 1] }

    expect { run_twap(OrderByTWAPCommand.new, 3) }.to output(/3 accepted, 0 rejected/).to_stdout

    expect([closed_connection, closed_connection]).to eq([1, 2])
    expect(@server.requests.map(&:first)).to eq([1, 2, 2])
  end

  it 'reports partial results after a lost order response without replaying that slice' do
    start_server { |_path, number| [number == 2 ? nil : acceptance, false] }
    command = OrderByTWAPCommand.new

    expect { run_twap(command, 3) }.to output(/1 accepted, 0 rejected, 1 unverified, 1 unattempted\./).to_stdout
    expect(closed_connection).to eq(1)
    expect(@server.requests.map(&:first)).to eq([1, 1])

    expect { run_twap(command, 1) }.to output(/1 accepted, 0 rejected/).to_stdout
    expect(closed_connection).to eq(2)
    expect(@server.requests.map(&:first)).to eq([1, 1, 2])
  end

  {
    'an HTML gateway response' => ['<html>Bad Gateway</html>', '502 Bad Gateway'],
    'a gateway response with an exchange error body' => [{ 'status' => -200 }, '502 Bad Gateway'],
    'a gateway response with an acceptance ID' => [
      { 'child_order_acceptance_id' => 'JRF20180101-000000-000001' }, '502 Bad Gateway'
    ],
    'a malformed success response' => ['[', '200 OK'],
    'an empty success response' => ['', '200 OK'],
    'a success response with only an error message' => [{ 'error_message' => 'Order unavailable' }, '200 OK'],
    'a success response with a blank acceptance ID' => [{ 'child_order_acceptance_id' => ' ' }, '200 OK'],
    'a success response with a NUL-only acceptance ID' => [{ 'child_order_acceptance_id' => "\0" }, '200 OK'],
    'a client error without an exchange rejection' => [{}, '400 Bad Request']
  }.each do |description, (body, status)|
    it "stops submitting and exits unsuccessfully after #{description}" do
      start_server { |_path, number| number == 2 ? [body, false, status] : [acceptance, false] }

      expect do
        expect do
          Bitflyer::Cli::Runner.start(%w[order_by_twap -a 0.01 -t buy -n 3 -i 0])
        end.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
      end.to output(/1 accepted, 0 rejected, 1 unverified, 1 unattempted\./).to_stdout

      expect(closed_connection).to eq(1)
      expect(@server.requests.map { |_, method, path| [method, path] }).to eq([['POST', order_path]] * 2)
    end
  end

  context 'when placing a price-based order' do
    let(:ticker_path) { '/v1/ticker?product_code=FX_BTC_JPY' }
    let(:parent_order_path) { '/v1/me/sendparentorder' }
    let(:parent_acceptance) { { 'parent_order_acceptance_id' => 'JRF20180101-000000-000001' } }

    it 'reads the ticker and submits a limit order on one TLS connection, signing only the order' do
      start_server { |_path, number| number == 1 ? [{ best_bid: 999_000, best_ask: 1_000_000 }, false] : [acceptance, false] }

      expect { Bitflyer::Cli::Runner.start(%w[order_by_best -a 0.01 -t buy]) }
        .to output(/An order is created buy \/ 999000/).to_stdout

      expect(closed_connection).to eq(1)
      expect(@server.requests.map { |id, method, path| [id, method, path] })
        .to eq([[1, 'GET', ticker_path], [1, 'POST', order_path]])
      expect_unsigned_request(@server.requests[0])
      expect_signed_request(@server.requests[1])
    end

    it 'reads the ticker and submits an IFDOCO order on one TLS connection, signing only the order' do
      start_server { |_path, number| number == 1 ? [{ ltp: 1_000_000 }, false] : [parent_acceptance, false] }

      expect { Bitflyer::Cli::Runner.start(%w[ifdoco_by_range -a 0.01 -t buy -r 10000 -p 60]) }
        .to output(/Send market order BUY/).to_stdout

      expect(closed_connection).to eq(1)
      expect(@server.requests.map { |id, method, path| [id, method, path] })
        .to eq([[1, 'GET', ticker_path], [1, 'POST', parent_order_path]])
      expect_unsigned_request(@server.requests[0])
      expect_signed_request(@server.requests[1])
    end

    it 'sends only the ticker GET for an IFDOCO dry run without credentials' do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with('BITFLYER_API_KEY', nil).and_return(nil)
      allow(ENV).to receive(:fetch).with('BITFLYER_API_SECRET', nil).and_return(nil)
      start_server { [{ ltp: 1_000_000 }, false] }

      expect { Bitflyer::Cli::Runner.start(%w[ifdoco_by_range -a 0.01 -t buy -r 10000 -p 60 --dry-run]) }
        .to output(/IFDOCO dry run/).to_stdout

      expect(closed_connection).to eq(1)
      expect(@server.requests.map { |id, method, path| [id, method, path] }).to eq([[1, 'GET', ticker_path]])
      expect_unsigned_request(@server.requests[0])
    end
  end

  context 'when an order response has corrupt gzip data' do
    let(:corrupt_response) { ['invalid compressed bytes', false, '200 OK', { 'Content-Encoding' => 'gzip' }] }

    it 'reports the first TWAP slice as unverified and exits without submitting the next slice' do
      start_server { corrupt_response }
      stub_const('ARGV', %w[order_by_twap -a 0.01 -t buy -n 2 -i 0])

      expect { run_executable }.to output(/0 accepted, 0 rejected, 1 unverified, 1 unattempted\./).to_stdout
      expect(closed_connection).to eq(1)
      expect(@server.requests.map { |id, method, path| [id, method, path] }).to eq([[1, 'POST', order_path]])
    end

    it 'reports unverified acceptance for a single limit order without a backtrace' do
      ticker_path = '/v1/ticker?product_code=FX_BTC_JPY'
      start_server do |path|
        path == ticker_path ? [{ best_bid: 999_000, best_ask: 1_000_000 }, false] : corrupt_response
      end
      stub_const('ARGV', %w[order_by_best -a 0.01 -t buy])

      expect { run_executable }
        .to output("Could not verify order acceptance: Could not decompress HTTP response\n").to_stderr
        .and output('').to_stdout
      expect(closed_connection).to eq(1)
      expect(@server.requests.map { |id, method, path| [id, method, path] })
        .to eq([[1, 'GET', ticker_path], [1, 'POST', order_path]])
    end

    def run_executable
      expect { load File.expand_path('../../../../exe/bitflyer', __dir__) }
        .to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
    end
  end

  context 'when looking up a protective stop', :stop_state do
    let(:position_rows) { [position(side: 'BUY', price: 1_000_000, size: 0.1)] }
    let(:parent_orders) do
      %w[JCO-first JCO-second].map { |id| { parent_order_id: id, parent_order_type: 'STOP' } }
    end
    let(:stop_submission_path) { '/v1/me/sendparentorder' }
    let(:lookup_requests) do
      [
        [1, 'GET', positions_path],
        [1, 'GET', positions_path],
        [1, 'GET', active_parent_orders_path],
        [1, 'GET', '/v1/me/getparentorder?parent_order_id=JCO-first'],
        [1, 'GET', '/v1/me/getparentorder?parent_order_id=JCO-second']
      ]
    end
    let(:submission_requests) { lookup_requests + [[1, 'GET', positions_path], [1, 'POST', stop_submission_path]] }

    it 'checks positions and multiple candidates and submits on one TLS connection' do
      start_stop_server

      expect { run_stop }.to output(/Set stop order/).to_stdout

      expect_stop_requests(submission_requests)
      expect_signed_requests
    end

    it 'closes the connection without submitting when a matching stop exists' do
      start_stop_server(second_detail: stop_detail(995_000))

      expect { run_stop }.to output(/Existing stop order.*JCO-second/).to_stdout

      expect_stop_requests(lookup_requests)
    end

    it 'closes the connection without posting when a same-side stop has a different trigger' do
      start_stop_server(second_detail: stop_detail(990_000))

      expect { run_stop }.to raise_error(Thor::Error, 'Conflicting active stop orders: JCO-second')

      expect_stop_requests(lookup_requests)
    end

    it 'closes the connection without submitting when a detail lookup fails' do
      start_stop_server(second_detail: { status: -200 })

      expect { run_stop }.to raise_error(StopByRangeCommand::LookupFailed, /JCO-second/)

      expect_stop_requests(lookup_requests)
    end

    it 'does not replay a submission whose response is lost' do
      start_stop_server(submission: nil)

      expect { run_stop }.to raise_error(Bitflyer::Cli::StopSubmission::Unverified, /communication error/)

      expect_stop_requests(submission_requests)
    end

    def run_stop
      StopByRangeCommand.new.run(thor_options(range: 5000))
    end

    def stop_detail(trigger_price, side: 'SELL')
      {
        order_method: 'SIMPLE',
        parameters: [{ product_code: 'FX_BTC_JPY', condition_type: 'STOP', side: side, trigger_price: trigger_price,
                       size: 0.1 }]
      }
    end

    def start_stop_server(second_detail: stop_detail(990_000, side: 'BUY'),
                          submission: { parent_order_acceptance_id: 'accepted' })
      first_detail = stop_detail(980_000, side: 'BUY')
      responses = [position_rows, position_rows, parent_orders, first_detail, second_detail, position_rows, submission]
      start_server { |_path, number| [responses.fetch(number - 1, submission), false] }
    end

    def expect_stop_requests(requests)
      expect(closed_connection).to eq(1)
      expect(@server.requests.map { |id, method, path| [id, method, path] }).to eq(requests)
    end
  end

  context 'when offsetting a position', :stop_state do
    let(:position_rows) { [position(side: 'BUY', price: 1_000_000, size: 0.1)] }
    let(:acceptance_id) { acceptance.fetch('child_order_acceptance_id') }
    let(:previous_order_path) do
      "/v1/me/getchildorders?product_code=FX_BTC_JPY&child_order_acceptance_id=#{acceptance_id}"
    end
    let(:submission) { Bitflyer::Cli::CounterTradeSubmission.new('FX_BTC_JPY', 'key') }

    it 'rechecks the position after protective stops and submits the offset on one TLS connection' do
      responses = { positions_path => position_rows, active_parent_orders_path => [], order_path => acceptance }
      start_server { |path| [responses.fetch(path), false] }

      expect { CounterTradeCommand.new.run }.to output("Clear position SELL / 0.1\n").to_stdout

      expect_counter_trade_requests([
        [1, 'GET', positions_path], [1, 'GET', active_parent_orders_path], [1, 'GET', positions_path],
        [1, 'POST', order_path]
      ])
    end

    context 'with an active IFDOCO strategy' do
      let(:parent_id) { 'JCO-strategy' }
      let(:detail_path) { "/v1/me/getparentorder?parent_order_id=#{parent_id}" }
      let(:lookup_requests) do
        [[1, 'GET', positions_path], [1, 'GET', active_parent_orders_path], [1, 'GET', detail_path]]
      end

      %w[BUY SELL].zip(%w[SELL BUY]).each do |entry_side, exit_side|
        it "reports the parent ID and sends no POST after a filled #{entry_side} entry with #{exit_side} exits" do
          positions = [position(side: entry_side, price: 1_000_000, size: 0.1)]
          start_ifdoco_server(positions, ifdoco_detail(entry_side, exit_side))

          expect { CounterTradeCommand.new.run }.to raise_error(Thor::Error, /Active IFDOCO exit.*JCO-strategy/)
          expect_counter_trade_requests(lookup_requests)
        end
      end

      it 'rechecks exposure before submitting the offset when the verified exits are on the other side' do
        start_ifdoco_server(position_rows, ifdoco_detail('SELL', 'BUY'))

        expect { CounterTradeCommand.new.run }.to output("Clear position SELL / 0.1\n").to_stdout
        expect_counter_trade_requests(lookup_requests + [[1, 'GET', positions_path], [1, 'POST', order_path]])
      end

      it 'reports the parent ID and sends no POST when exit details are incomplete' do
        start_ifdoco_server(position_rows, { order_method: 'IFDOCO', parameters: [] })

        expect { CounterTradeCommand.new.run }.to raise_error(Thor::Error, /Could not verify.*IFDOCO.*JCO-strategy/)
        expect_counter_trade_requests(lookup_requests)
      end

      def start_ifdoco_server(positions, detail)
        parent = { parent_order_id: parent_id, parent_order_type: 'IFDOCO', parent_order_state: 'ACTIVE',
                   size: 0.1, executed_size: 0.1 }
        responses = { positions_path => positions, active_parent_orders_path => [parent],
                      detail_path => detail, order_path => acceptance }
        start_server { |path| [responses.fetch(path), false] }
      end

      def ifdoco_detail(entry_side, exit_side)
        legs = [['MARKET', entry_side], ['LIMIT', exit_side], ['STOP', exit_side]].map do |condition, side|
          { product_code: 'FX_BTC_JPY', condition_type: condition, side: side, size: 0.1 }
        end
        { parent_order_id: parent_id, order_method: 'IFDOCO', parameters: legs }
      end
    end

    {
      '401 Unauthorized' => 'Invalid API key',
      '503 Service Unavailable' => 'Positions unavailable'
    }.each do |status, message|
      it "prints the position lookup error for HTTP #{status} and exits without trading" do
        body = { 'status' => -200, 'error_message' => message }
        start_server { [body, false, status] }
        stub_const('ARGV', %w[counter_trade])

        expect do
          expect { load File.expand_path('../../../../exe/bitflyer', __dir__) }
            .to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
        end.to output("Failed to look up positions: #{body.inspect}\n").to_stderr.and output('').to_stdout

        expect_counter_trade_requests([[1, 'GET', positions_path]])
        expect(submission.pending).to be_nil
      end
    end

    it 'looks up the previous fill and confirms the resulting exposure on one TLS connection' do
      start_reconciliation_server([])

      expect { CounterTradeCommand.new.run }.to output("You don't have any position now.\n").to_stdout

      expect_counter_trade_requests([[1, 'GET', previous_order_path], [1, 'GET', positions_path]])
      expect(submission.pending).to be_nil
    end

    it 'keeps the record and suppresses another order while exposure is stale' do
      start_reconciliation_server(position_rows)

      expect { CounterTradeCommand.new.run }.to raise_error(Thor::Error, /exposure is not confirmed/)

      expect_counter_trade_requests([[1, 'GET', previous_order_path], [1, 'GET', positions_path]])
      expect(submission.pending).to include('acceptance_id' => acceptance_id)
    end

    def start_reconciliation_server(positions)
      submission.record(BigDecimal('0.1'), acceptance_id)
      fill = acceptance.merge('child_order_state' => 'COMPLETED', 'executed_size' => 0.1)
      start_server { |path| [path == positions_path ? positions : [fill], false] }
    end

    def expect_counter_trade_requests(requests)
      expect(closed_connection).to eq(1)
      expect(@server.requests.map { |id, method, path| [id, method, path] }).to eq(requests)
      expect_signed_requests
    end
  end

  it 'uses one TLS connection for startup and multiple summary refreshes and closes it on interrupt' do
    start_server { |path| [path == positions_path ? [] : { collateral: 50_000 }, false] }
    feed = stub_realtime_client
    allow(feed).to receive(:disconnected=)
    allow(feed).to receive(:executions_fx_btc_jpy=)
    command = SummaryCommand.new
    refreshed = Queue.new
    elapsed = 0
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_wrap_original do |clock, id|
      clock.call(id) + elapsed
    end
    allow(command).to receive(:sleep).with(5) do |seconds|
      if elapsed == 10
        refreshed << true
        Thread.stop
      end
      elapsed += seconds
    end
    allow(command).to receive(:sleep).with(0.1) do
      Timeout.timeout(5) { refreshed.pop }
      raise Interrupt
    end

    expect { command.run }.to output(/Position: 0/).to_stdout

    expect(closed_connection).to eq(1)
    expect(@server.requests.map { |id, method, path| [id, method, path] })
      .to eq([[1, 'GET', positions_path], [1, 'GET', collateral_path]] * 3)
    expect_signed_requests
  end

  it 'renders the last complete snapshot as stale after a bodyless 503 and recovers on the next poll' do
    http = instance_double(Net::HTTP, started?: false)
    allow(Net::HTTP).to receive(:start).and_return(http)
    positions = [[position(side: 'BUY', price: 1_000_000, size: 0.1)],
                 [position(side: 'BUY', price: 1_000_000, size: 0.2)]]
    allow(http).to receive(:request).with(an_object_having_attributes(path: positions_path))
                                   .and_return(*positions.map { |rows| json_response(rows) })
    unavailable = instance_double(Net::HTTPServiceUnavailable, body: nil, code: '503')
    allow(http).to receive(:request).with(an_object_having_attributes(path: collateral_path))
                                   .and_return(json_response(collateral: 50_000), unavailable,
                                               json_response(collateral: 60_000))

    expect_summary_refresh_recovery(build_summary_command)
  end

  it 'renders the last complete snapshot as stale after an HTTPS proxy 407 and recovers on the next poll' do
    http = instance_double(Net::HTTP, started?: true, finish: nil)
    proxy_response = Net::HTTPProxyAuthenticationRequired.new('1.1', '407', 'Proxy Authentication Required')
    expect(Net::HTTP).to receive(:start).with('api.bitflyer.jp', 443, use_ssl: true, keep_alive_timeout: 30)
                                       .exactly(3).times.and_invoke(->(*) { http }, ->(*) { proxy_response.value },
                                                                    ->(*) { http })
    positions = [[position(side: 'BUY', price: 1_000_000, size: 0.1)],
                 [position(side: 'BUY', price: 1_000_000, size: 0.2)]]
    allow(http).to receive(:request).with(an_object_having_attributes(path: positions_path))
                                   .and_return(*positions.map { |rows| json_response(rows) })
    allow(http).to receive(:request).with(an_object_having_attributes(path: collateral_path))
                                   .and_return(json_response(collateral: 50_000), json_response(collateral: 60_000))

    command = build_summary_command
    command.send(:close_persistent_http_client)

    expect { expect_summary_refresh_recovery(command) }.to output(/Failed to look up positions:.*407/).to_stderr
  end

  def build_summary_command
    feed = stub_realtime_client
    allow(feed).to receive(:disconnected=)
    allow(feed).to receive(:executions_fx_btc_jpy=) { |callback| callback.call([{ 'price' => 1_000_000 }]) }
    SummaryCommand.new
  end

  def expect_summary_refresh_recovery(command)
    poller = nil
    allow(command).to receive(:start_feed).and_wrap_original { |start| start.call.tap(&:join) }
    allow(Thread).to receive(:new) do |&poll|
      poller = Fiber.new(&poll)
      poller.resume
      instance_double(Thread, kill: nil)
    end
    allow(command).to receive(:sleep).with(5) { Fiber.yield }
    expect(command).to receive(:sleep).with(0.1).exactly(3).times.and_invoke(
      ->(_) { poller.resume },
      ->(_) { poller.resume },
      ->(_) { raise Interrupt }
    )

    expect { command.run }.to output(satisfy do |output|
      initial, stale, recovered = output.split("\e[4F\e[0J").drop(1)
      expect(initial).to include('Position: 1,000,000 * 0.1', 'Balance:  50,000')
      expect(initial).not_to include('[stale]')
      expect(stale).to include('Position: 1,000,000 * 0.1', 'Balance:  50,000', '[stale]')
      expect(recovered).to include('Position: 1,000,000 * 0.2', 'Balance:  60,000')
      expect(recovered).not_to include('[stale]')
    end).to_stdout
  end

  {
    '301' => Net::HTTPMovedPermanently,
    '407' => Net::HTTPProxyAuthenticationRequired,
    '502' => Net::HTTPBadGateway
  }.each do |status, response_class|
    it "renders the last complete snapshot as stale after a CONNECT #{status} and recovers on the next poll" do
      http = instance_double(Net::HTTP, started?: false)
      proxy_response = response_class.new('1.1', status, 'Tunnel rejected')
      expect(Net::HTTP).to receive(:start).with('api.bitflyer.jp', 443, use_ssl: true, keep_alive_timeout: 30)
                                         .exactly(3).times.and_invoke(->(*) { http }, ->(*) { proxy_response.value },
                                                                      ->(*) { http })
      positions = [[position(side: 'BUY', price: 1_000_000, size: 0.1)],
                   [position(side: 'BUY', price: 1_000_000, size: 0.2)]]
      allow(http).to receive(:request).with(an_object_having_attributes(path: positions_path))
                                     .and_return(*positions.map { |rows| json_response(rows) })
      allow(http).to receive(:request).with(an_object_having_attributes(path: collateral_path))
                                     .and_return(json_response(collateral: 50_000), json_response(collateral: 60_000))
      feed = stub_realtime_client
      allow(feed).to receive(:disconnected=)
      allow(feed).to receive(:executions_fx_btc_jpy=) { |callback| callback.call([{ 'price' => 1_000_000 }]) }

      command = SummaryCommand.new
      poller = nil
      allow(command).to receive(:start_feed).and_wrap_original { |start| start.call.tap(&:join) }
      allow(Thread).to receive(:new) do |&poll|
        poller = Fiber.new(&poll)
        poller.resume
        instance_double(Thread, kill: nil)
      end
      allow(command).to receive(:sleep).with(5) { Fiber.yield }
      expect(command).to receive(:sleep).with(0.1).exactly(3).times.and_invoke(
        lambda do |_|
          command.send(:close_persistent_http_client)
          poller.resume
        end,
        ->(_) { poller.resume },
        ->(_) { raise Interrupt }
      )

      expect { command.run }.to output(satisfy do |output|
        initial, stale, recovered = output.split("\e[4F\e[0J").drop(1)
        expect(initial).to include('Position: 1,000,000 * 0.1', 'Balance:  50,000')
        expect(initial).not_to include('[stale]')
        expect(stale).to include('Position: 1,000,000 * 0.1', 'Balance:  50,000', '[stale]')
        expect(recovered).to include('Position: 1,000,000 * 0.2', 'Balance:  60,000')
        expect(recovered).not_to include('[stale]')
      end).to_stdout.and output(/Failed to look up positions: HTTPS proxy tunnel failed \(status #{status}\)/).to_stderr
    end
  end

  def json_response(payload)
    instance_double(Net::HTTPOK, code: '200', body: JSON.generate(payload))
  end

  def run_twap(command, slices)
    command.run(thor_options(amount: 0.01, type: 'buy', number_of_times: slices, interval: 0))
  end

  def start_server(&reply)
    @server = KeepAliveHTTPSServer.new(&reply)
    store = OpenSSL::X509::Store.new
    store.add_cert(@server.certificate)
    stub_const('Bitflyer::HTTP::BASE_URL', @server.url)
    allow(Net::HTTP).to receive(:start).and_wrap_original do |original, host, port, **options, &session|
      expect([host, port]).to eq(['127.0.0.1', URI(@server.url).port])
      original.call(host, port, nil, options.merge(cert_store: store, open_timeout: 2, read_timeout: 2), &session)
    end
  end

  def closed_connection
    Timeout.timeout(5) { @server.closed_connections.pop }
  end

  def expect_signed_requests
    @server.requests.each { |request| expect_signed_request(request) }
  end

  def expect_signed_request(request)
    _, method, path, headers, body = request
    signed_data = headers.fetch('access-timestamp') + method + path + body
    expect(headers.fetch('access-key')).to eq('key')
    expect(headers.fetch('access-sign')).to eq(OpenSSL::HMAC.hexdigest('sha256', 'secret', signed_data))
  end

  def expect_unsigned_request(request)
    _, _, _, headers, = request
    expect(headers.keys).not_to include('access-key', 'access-timestamp', 'access-sign')
  end
end
