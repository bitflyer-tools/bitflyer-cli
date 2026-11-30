# frozen_string_literal: true

require 'thor'
require 'bitflyer/cli/active_stop_classifier'
require 'bitflyer/cli/parent_order_lookup'
require 'bitflyer/cli/persistent_http_client'
require 'bitflyer/cli/stop_submission'
require 'bitflyer/cli/stop_submission_record'
require 'bitflyer/cli/terminal_text'

module Bitflyer
  module Cli
    class ProtectiveStopCheck
      PROTECTIVE_STOP_TYPES = %w[STOP STOP_LIMIT TRAIL].freeze
      EXIT_STRATEGIES = { 'OCO' => 2, 'IFDOCO' => 3 }.freeze

      def initialize(client, product_code)
        @product_code = product_code
        @lookup = ParentOrderLookup.new(client, product_code)
        @classifier = ActiveStopClassifier.new(client, product_code)
      end

      def verify!(offset_side)
        verify_active_orders!(offset_side)
        verify_local_submissions!
      end

      private

      def verify_active_orders!(offset_side)
        order = @lookup.find_active { |entry| protective_stop?(entry, offset_side) }
        return unless order

        raise Thor::Error, "Active protective stop#{order_identifier(order)} conflicts with the counter trade."
      rescue ParentOrderLookup::LookupFailed, *PersistentHTTPClient::COMMUNICATION_ERRORS => e
        raise Thor::Error, "Could not verify active protective stops: #{e.message}"
      end

      def verify_local_submissions!
        directory = StopSubmission.state_directory
        local_submission_names(directory).each do |name|
          path = File.join(directory, name)
          value = StopSubmissionRecord.read_file(path)
          next unless value && StopSubmissionRecord.parse(value).first == StopSubmissionRecord::UNVERIFIED

          raise Thor::Error, 'A protective stop submission is unverified. Reconcile it before counter trading. ' \
                             "Submission record: #{TerminalText.escape(path)}"
        end
      end

      def local_submission_names(directory)
        SubmissionStateDirectory.prepare(directory)
        names = Dir.children(directory)
        StopSubmissionRecord.migrate_completions(directory, names)
        names.grep(/\A[0-9a-f]{64}\z/)
      end

      def protective_stop?(order, offset_side)
        strategy = order['parent_order_type']
        return verify_exits!(order, offset_side, strategy) if EXIT_STRATEGIES.key?(strategy)

        case ActiveStopClassifier.from_list(order, offset_side, stop_types: PROTECTIVE_STOP_TYPES)
        when :not_stop, :opposite_side then false
        when :same_side then true
        else protective_stop_from_detail?(order, offset_side)
        end
      end

      def protective_stop_from_detail?(order, offset_side)
        detail = @classifier.parent_order_detail(order.fetch('parent_order_id'))
        type = order['parent_order_type']
        return verified_stop_side(detail, order, type) == offset_side if PROTECTIVE_STOP_TYPES.include?(type)

        strategy = detail['order_method']
        return verify_exits!(order, offset_side, strategy, detail) if EXIT_STRATEGIES.key?(strategy)

        parameter = @classifier.standalone_stop(detail, stop_types: PROTECTIVE_STOP_TYPES)
        parameter ? verified_side(parameter, order) == offset_side : false
      end

      def verified_stop_side(detail, order, type)
        parameter = @classifier.standalone_stop(detail, stop_types: [type])
        return verified_side(parameter, order) if parameter

        raise Thor::Error, "Could not verify active protective stops: unknown order type#{order_identifier(order)}."
      end

      def verified_side(parameter, order)
        side = parameter['side']
        return side if %w[BUY SELL].include?(side)

        raise Thor::Error, "Could not verify active protective stops: unknown side#{order_identifier(order)}."
      end

      def verify_exits!(order, offset_side, strategy, detail = nil)
        identifier = order_identifier(order)
        error = "Could not verify active #{strategy} exits#{identifier}."
        order_id = order['parent_order_id']
        detail ||= @classifier.parent_order_detail(order_id) if nonblank_string?(order_id)
        raise Thor::Error, error unless valid_exit_detail?(detail, strategy)

        return false unless conflicting_exit?(detail, offset_side)

        raise Thor::Error, "Active #{strategy} exit#{identifier} can conflict with the counter trade."
      rescue ParentOrderLookup::LookupFailed, *PersistentHTTPClient::COMMUNICATION_ERRORS
        raise Thor::Error, error
      end

      def conflicting_exit?(detail, offset_side)
        detail.fetch('parameters').last(2).any? do |leg|
          leg['product_code'] == @product_code && leg['side'] == offset_side
        end
      end

      def valid_exit_detail?(detail, strategy)
        return false unless detail && detail['order_method'] == strategy

        legs = detail.fetch('parameters')
        legs.size == EXIT_STRATEGIES.fetch(strategy) && legs.all? do |leg|
          leg.is_a?(Hash) && %w[BUY SELL].include?(leg['side']) &&
            valid_exit_product?(leg['product_code'], strategy)
        end
      end

      def valid_exit_product?(product_code, strategy)
        strategy == 'OCO' ? nonblank_string?(product_code) : product_code == @product_code
      end

      def nonblank_string?(value)
        value.is_a?(String) && !value.strip.empty?
      end

      def order_identifier(order)
        id = order.values_at('parent_order_id', 'parent_order_acceptance_id').find do |value|
          nonblank_string?(value)
        end
        " (#{TerminalText.escape(id)})" if id
      end
    end
  end
end
