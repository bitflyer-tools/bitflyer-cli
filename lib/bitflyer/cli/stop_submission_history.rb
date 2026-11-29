# frozen_string_literal: true

require 'bigdecimal'
require 'thor'
require 'bitflyer/cli/parent_order_lookup'
require 'bitflyer/cli/persistent_http_client'
require 'bitflyer/cli/terminal_text'

module Bitflyer
  module Cli
    module StopSubmissionHistory
      HISTORY_REQUEST_LIMIT = 10
      TERMINAL_STATES = %w[CANCELED EXPIRED REJECTED COMPLETED].freeze
      ACCEPTANCE_ID = 'parent_order_acceptance_id'

      def self.terminal_state(pending, lookup, path)
        state, order = find_terminal_order(pending, lookup, path)
        confirm_zero_fill!(order, state, pending, path) if order && state != 'COMPLETED'
        state
      end

      def self.find_terminal_order(pending, lookup, path)
        matches_pending = ->(entry) { entry[ACCEPTANCE_ID] == pending }
        lookup.find_across_states(TERMINAL_STATES, max_requests: HISTORY_REQUEST_LIMIT, &matches_pending)
      rescue ParentOrderLookup::RequestLimitExceeded
        raise Thor::Error, "Stop order #{TerminalText.escape(pending)} still requires reconciliation after " \
                           "#{HISTORY_REQUEST_LIMIT} history requests. Submission record: #{path}"
      rescue ParentOrderLookup::LookupFailed => e
        raise ParentOrderLookup::LookupFailed, "#{e.message} Submission record: #{path}"
      rescue *PersistentHTTPClient::COMMUNICATION_ERRORS => e
        raise ParentOrderLookup::LookupFailed,
              "Failed to look up terminal parent orders: #{e.message}. Submission record: #{path}"
      end

      def self.confirm_zero_fill!(order, state, pending, path)
        executed_size = BigDecimal(order['executed_size'].to_s, exception: false)
        return if executed_size&.zero?

        detail = if executed_size&.finite? && executed_size.positive?
                   "executed #{executed_size.to_s('F')} BTC. Wait for the position to reflect the fill before retrying."
                 else
                   'has an unconfirmed executed size. Check the order in bitFlyer before retrying.'
                 end
        raise Thor::Error,
              "Previous stop order (#{TerminalText.escape(pending)}, #{state}) #{detail} Submission record: #{path}"
      end

      private_class_method :find_terminal_order, :confirm_zero_fill!
    end
  end
end
