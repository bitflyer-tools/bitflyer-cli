# frozen_string_literal: true

require 'thor'
require 'bitflyer/cli/command/cancel_all_command'
require 'bitflyer/cli/command/cancel_order_command'
require 'bitflyer/cli/command/counter_trade_command'
require 'bitflyer/cli/command/executions_command'
require 'bitflyer/cli/command/ifdoco_by_range_command'
require 'bitflyer/cli/command/open_orders_command'
require 'bitflyer/cli/command/order_by_best_command'
require 'bitflyer/cli/command/order_by_twap_command'
require 'bitflyer/cli/command/stop_by_range_command'
require 'bitflyer/cli/command/summary_command'
require 'bitflyer/cli/version'

module Bitflyer
  module Cli
    class Runner < Thor
      def self.exit_on_failure? = true

      def initialize(args = [], local_options = {}, config = {})
        if config[:current_command]&.name == 'executions' && local_options.is_a?(Array)
          validate_execution_options(local_options, config.fetch(:command_options))
        end
        super
      end

      desc 'cancel_all', 'request cancellation of all child orders for FX_BTC_JPY'
      long_desc 'Request cancellation of all child orders for FX_BTC_JPY. ' \
                'To cancel a parent strategy, use bitflyer cancel_order parent ID --confirm-parent.'
      def cancel_all
        CancelAllCommand.new.run
      end

      desc 'cancel_order TYPE ID', 'request cancellation of one child order or parent strategy'
      long_desc 'Use child or parent as TYPE and copy the order ID from open_orders. ' \
                'Canceling a parent strategy also cancels its associated orders and requires --confirm-parent.'
      method_option :confirm_parent, type: :boolean, default: false,
                                     desc: 'Confirm cancellation of the parent strategy and its associated orders'
      def cancel_order(type = nil, id = nil)
        CancelOrderCommand.new.run(type, id, confirm_parent: options[:confirm_parent])
      end

      desc 'counter_trade', 'offset nonzero net exposure with a market order'
      def counter_trade
        CounterTradeCommand.new.run
      end

      desc 'executions', 'show recent account executions for FX_BTC_JPY'
      method_option :child_order_id, type: :string, lazy_default: '', desc: 'Child order ID from open_orders'
      method_option :child_order_acceptance_id, type: :string, lazy_default: '',
                                                desc: 'Child order acceptance ID from TWAP output'
      method_option :all, type: :boolean, default: false, desc: 'Page through the full execution history'
      method_option :export, type: :string, lazy_default: '', banner: 'PATH',
                             desc: 'Write executions as CSV to PATH instead of printing a table'
      def executions
        ExecutionsCommand.new.run(child_order_id: options[:child_order_id],
                                  child_order_acceptance_id: options[:child_order_acceptance_id],
                                  all: options[:all], export: options[:export])
      end

      desc 'open_orders', 'show active child orders and parent strategies'
      def open_orders
        OpenOrdersCommand.new.run
      end

      desc 'order_by_best', 'create limit order by best price in the board'
      method_option :amount, aliases: 'a', type: :numeric, banner: 'amount', required: true
      method_option :type, aliases: 't', type: :string, banner: 'buy/sell', required: true
      def order_by_best
        OrderByBestCommand.new.run(options)
      end

      desc 'order_by_twap', 'order by using TWAP algorithm'
      method_option :amount, aliases: 'a', type: :numeric, banner: 'amount', required: true
      method_option :type, aliases: 't', type: :string, banner: 'buy/sell', required: true
      method_option :number_of_times, aliases: 'n', type: :numeric, banner: 'N', required: true
      method_option :interval, aliases: 'i', type: :numeric, banner: 'second', required: true
      method_option :dry_run, type: :boolean, desc: 'Preview the order plan without submitting'
      def order_by_twap
        counts = OrderByTWAPCommand.new.run(options)
        return if options[:dry_run]

        exit 1 if counts[:rejected].positive? || counts[:unverified].positive?
      end

      desc 'stop_by_range', 'create stop order by range based on current position'
      method_option :range, aliases: 'r', type: :numeric, banner: 'price range', required: true
      def stop_by_range
        StopByRangeCommand.new.run(options)
      end

      desc 'ifdoco_by_range', 'create IFDOCO order by range based on current price'
      method_option :amount, aliases: 'a', type: :numeric, banner: 'amount', required: true
      method_option :type, aliases: 't', type: :string, banner: 'buy/sell', required: true
      method_option :range, aliases: 'r', type: :numeric, banner: 'price range', required: true
      method_option :percentage, aliases: 'p', type: :numeric, banner: 'price ratio percentage', required: true
      method_option :dry_run, type: :boolean, desc: 'Preview the order plan without submitting'
      def ifdoco_by_range
        IFDOCOByRangeCommand.new.run(options)
      end

      desc 'summary', 'show current balance information'
      method_option :notify_webhook, type: :string, desc: 'Webhook URL (prefer --notify-webhook-file for credentials)'
      method_option :notify_webhook_file, type: :string, banner: 'PATH', desc: 'Read the alert webhook URL from a file'
      method_option :alert_price, type: :numeric, banner: 'price', desc: 'Notify when price crosses this value'
      method_option :alert_balance, type: :numeric, banner: 'balance', desc: 'Notify when balance drops below this'
      def summary = SummaryCommand.new(options).run

      private

      def validate_execution_options(arguments, command_options)
        arguments.take_while { |argument| argument != '--' }.each_with_index do |argument, index|
          name = (argument[Thor::Options::EQ_RE, 1] || argument[Thor::Options::LONG_RE, 1])
                 .to_s.tr('_', '-').sub(/\A--(?:no|skip)-/, '--')
          next unless %w[--child-order-id --child-order-acceptance-id --export].include?(name)

          validate_execution_option(name, argument, arguments[index + 1], command_options)
        end
      end

      def validate_execution_option(name, argument, following, command_options)
        tokens = [argument]
        tokens << following if !Thor::Options::EQ_RE.match?(argument) && execution_value_token?(following)
        key = name.delete_prefix('--').tr('-', '_')

        # Parse each occurrence before Thor can overwrite it with a later value.
        value = Thor::Options.new(command_options).parse(tokens)[key]
        raise Thor::MalformattedArgumentError, "No value provided for option '#{name}'" if value.nil? || value.empty?
      end

      def execution_value_token?(token)
        return false if token.nil? || token == '--'

        [Thor::Options::LONG_RE, Thor::Options::SHORT_RE, Thor::Options::EQ_RE,
         Thor::Options::SHORT_NUM, Thor::Options::SHORT_SQ_RE].none? { |pattern| pattern.match?(token) }
      end
    end
  end
end
