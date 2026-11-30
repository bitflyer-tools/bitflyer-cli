# frozen_string_literal: true

require 'colorize'
require 'thor'
require 'bitflyer/cli/alert_notifier'
require 'bitflyer/cli/has_http_client'
require 'bitflyer/cli/realtime_client'
require 'bitflyer/cli/model/position'
require 'bitflyer/cli/persistent_http_client'

class SummaryCommand # rubocop:disable Metrics/ClassLength
  include HasHTTPClient

  alias http_private_client persistent_http_client

  ALERT_QUEUE_CAPACITY = 32
  PRICE_FRESHNESS_LIMIT = 30 # seconds
  FEED_RETRY_DELAY = 1 # second

  def initialize(options = {})
    @alert_notifier = build_alert_notifier(options)
    update_balance
  rescue *Bitflyer::Cli::PersistentHTTPClient::COMMUNICATION_ERRORS => e
    raise HasHTTPClient::AccountLookupFailed, "Failed to look up account: #{e.message}"
  ensure
    close_persistent_http_client unless @account_snapshot
  end

  def run # rubocop:disable Metrics/MethodLength
    stdout = $stdout
    original_sync = stdout.sync
    feed_worker = poller = alert_worker = nil

    Thread.handle_interrupt(Interrupt => :never) do
      stdout.sync = true
      stdout.print "\e[?25l"
      @execution = nil
      @feed = nil
      alert_worker = start_alert_delivery if @alert_notifier
      feed_worker = start_feed
      poller = Thread.new { poll_account }
    end

    render(feed_worker)
  rescue Interrupt
    # exit
  ensure
    Thread.handle_interrupt(Interrupt => :never) do
      restore_display(feed_worker, poller, alert_worker, stdout, original_sync)
    end
  end

  private

  def start_feed
    # The worker inherits the Interrupt mask and accepts cancellation during network I/O.
    Thread.start do
      Thread.current.report_on_exception = false
      @feed = connect_feed
      Thread.handle_interrupt(Interrupt => :on_blocking) { subscribe_to_feed(@feed) }
    rescue Interrupt
      # Stopped by the display thread.
    end
  end

  def connect_feed
    Bitflyer::Cli::RealtimeClient.new
  rescue SocketError, SystemCallError, OpenSSL::SSL::SSLError
    Thread.handle_interrupt(Interrupt => :on_blocking) { sleep FEED_RETRY_DELAY }
    retry
  end

  def subscribe_to_feed(feed)
    feed.disconnected = ->(_error) { @execution = nil }
    feed.executions_fx_btc_jpy = ->(message) { message.each { |execution| record_execution(execution) } }
  end

  def record_execution(execution)
    price = Float(execution&.[]('price'), exception: false)
    return unless price&.finite? && price.positive?

    @execution = [price, monotonic_time]
    @alert_notifier&.check_price(price) { |message| enqueue_alert(message) }
  end

  def stop_workers(feed_worker, poller)
    poller&.kill&.join
  ensure
    stop_feed(feed_worker)
  end

  def stop_feed(feed_worker)
    feed_worker&.raise(Interrupt)
    feed_worker&.join
  ensure
    @feed&.shutdown if feed_worker
  end

  def restore_display(feed_worker, poller, alert_worker, stdout, original_sync)
    stop_workers(feed_worker, poller)
  ensure
    stop_alert_delivery(alert_worker, stdout, original_sync)
  end

  def stop_alert_delivery(alert_worker, stdout, original_sync)
    alert_worker&.kill&.join
  ensure
    @alert_queue = nil
    close_http_and_restore_cursor(stdout, original_sync)
  end

  def close_http_and_restore_cursor(stdout, original_sync)
    close_persistent_http_client
  ensure
    stdout&.print "\e[?25h"
    stdout.sync = original_sync if stdout
  end

  def render(feed_worker)
    puts "\n" * 3
    previous_frame = previous_inputs = nil

    loop do
      feed_worker.value unless feed_worker.alive?
      previous_inputs, previous_frame = redraw(previous_inputs, previous_frame)
      sleep 0.1
    end
  end

  def redraw(previous_inputs, previous_frame)
    inputs = [@account_snapshot, fresh_price]
    return previous_inputs, previous_frame if inputs == previous_inputs

    current_frame = frame(*inputs)
    print current_frame unless current_frame == previous_frame
    evaluate_balance_alert(*inputs)
    [inputs, current_frame]
  end

  def poll_account
    loop do
      sleep 5
      refresh_balance
    end
  end

  def refresh_balance
    update_balance
  rescue *Bitflyer::Cli::PersistentHTTPClient::COMMUNICATION_ERRORS
    mark_account_stale
  end

  def build_alert_notifier(options)
    webhook_url = resolve_webhook_url(options)
    thresholds = { alert_price: options[:alert_price], alert_balance: options[:alert_balance] }
    return if webhook_url.nil? && thresholds.values.all?(&:nil?)
    raise Thor::Error, 'Alert thresholds require --notify-webhook-file or --notify-webhook' unless webhook_url

    Bitflyer::Cli::AlertNotifier.new(webhook_url: webhook_url, **thresholds)
  rescue Bitflyer::Cli::AlertNotifier::InvalidWebhookURL
    if options[:notify_webhook_file]
      raise Thor::Error, '--notify-webhook-file must contain a valid HTTP or HTTPS URL', cause: nil
    end

    raise Thor::Error, '--notify-webhook must be a valid HTTP or HTTPS URL'
  end

  def resolve_webhook_url(options)
    path = options[:notify_webhook_file]
    return options[:notify_webhook] unless path
    raise Thor::Error, 'Use only one of --notify-webhook-file and --notify-webhook' if options[:notify_webhook]

    File.binread(path).strip
  rescue SystemCallError, IOError, ArgumentError
    raise Thor::Error, 'Could not read the file specified by --notify-webhook-file'
  end

  def start_alert_delivery
    queue = @alert_queue = SizedQueue.new(ALERT_QUEUE_CAPACITY)
    @alert_drop_lock = Mutex.new
    @dropped_alerts = 0
    Thread.start do
      loop do
        @alert_notifier.deliver(queue.pop)
        report_dropped_alerts
      end
    end
  end

  def enqueue_alert(message)
    @alert_queue.push(message, true)
  rescue ThreadError
    @alert_drop_lock.synchronize { @dropped_alerts += 1 }
  end

  def report_dropped_alerts
    dropped = @alert_drop_lock.synchronize do
      count = @dropped_alerts
      @dropped_alerts = 0
      count
    end
    warn "Dropped #{dropped} alert webhook notification(s): delivery queue is full" if dropped.positive?
  end

  def evaluate_balance_alert(account_snapshot, price)
    return unless @alert_notifier

    position, balance, stale = account_snapshot
    estimated_balance, = marked_balance(price, position, balance) if price && !stale
    @alert_notifier.check_balance(estimated_balance) { |message| enqueue_alert(message) }
  end

  def update_balance
    position = fetch_position
    balance = fetch_collateral
    @account_snapshot = [position, balance, false].freeze
  rescue HasHTTPClient::AccountLookupFailed => e
    raise unless @account_snapshot

    warn e.message
    mark_account_stale
  end

  def mark_account_stale
    @account_snapshot = [*@account_snapshot.first(2), true].freeze if @account_snapshot
  end

  def frame(account_snapshot, price)
    position, balance, stale = account_snapshot
    average = position.average.to_i
    values = price ? marked_values(price, position, balance, average) : "Spread:   N/A\nBalance:  N/A (N/A)"
    <<~EOS
      \e[4F\e[0JCurrent:  #{price ? group_digits(price.to_i) : 'Stale'}
      Position: #{group_digits(average)} * #{position.size.to_f}
      #{values}#{' [stale]' if stale}
    EOS
  end

  def marked_values(price, position, balance, average)
    estimated_balance, profit = marked_balance(price, position, balance)
    spread = position.flat? ? 0 : price.to_i - average
    <<~EOS.chomp
      Spread:   #{colored_amount(spread)}
      Balance:  #{group_digits(estimated_balance).ljust(15, ' ')} (#{colored_amount(profit)})
    EOS
  end

  def marked_balance(price, position, balance)
    profit = position.profit(price).to_i
    [balance + profit, profit]
  end

  def colored_amount(amount)
    formatted = group_digits(amount)
    amount >= 0 ? "+#{formatted.colorize(:green)}" : formatted.colorize(:red)
  end

  def group_digits(amount)
    amount.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\1,').reverse
  end

  def fresh_price
    price, received_at = @execution
    price if received_at && monotonic_time - received_at < PRICE_FRESHNESS_LIMIT
  end

  def monotonic_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
