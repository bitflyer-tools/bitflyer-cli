# frozen_string_literal: true

require 'bitflyer/cli/parent_order_lookup'
require 'bitflyer/cli/terminal_text'

module Bitflyer
  module Cli
    # Shared between StopOrderMatcher and ProtectiveStopCheck so both agree on
    # when a list row is enough to classify an active order and when its
    # detail must be consulted instead.
    class ActiveStopClassifier
      STOP_TYPES = %w[STOP].freeze
      NON_STOP_TYPES = %w[LIMIT MARKET STOP_LIMIT TRAIL IFD OCO IFDOCO].freeze

      def self.from_list(order, expected_side, stop_types: STOP_TYPES)
        type, side = order.values_at('parent_order_type', 'side')
        return NON_STOP_TYPES.include?(type) ? :not_stop : :ambiguous unless stop_types.include?(type)
        return :ambiguous unless %w[BUY SELL].include?(side)

        side == expected_side ? :same_side : :opposite_side
      end

      def initialize(client, product_code)
        @client = client
        @product_code = product_code
      end

      # Returns the sole STOP parameter (string keys) for a standalone order on
      # @product_code, or nil if the detail shows it isn't one.
      def resolve(order)
        standalone_stop(parent_order_detail(order.fetch('parent_order_id')))
      end

      def standalone_stop(detail, stop_types: STOP_TYPES)
        parameters = detail.fetch('parameters')
        return unless detail['order_method'] == 'SIMPLE' && parameters.size == 1

        parameter = parameters.first
        parameter if stop_for_product?(parameter, stop_types)
      end

      def parent_order_detail(order_id)
        detail = @client.parent_order(parent_order_id: order_id)
        return detail if valid_detail?(detail)

        escaped_id = TerminalText.escape(order_id.to_s)
        raise ParentOrderLookup::LookupFailed, "Failed to look up parent order #{escaped_id}: #{detail.inspect}"
      end

      private

      def valid_detail?(detail)
        return false unless detail.is_a?(Hash) && detail['parameters'].is_a?(Array)

        detail['order_method'] != 'SIMPLE' || valid_simple_parameters?(detail.fetch('parameters'))
      end

      def valid_simple_parameters?(parameters)
        parameter = parameters.first
        return false unless parameters.size == 1 && parameter.is_a?(Hash)
        return false unless parameter.values_at('product_code', 'condition_type').all?(String)

        !stop_for_product?(parameter, STOP_TYPES) || %w[BUY SELL].include?(parameter['side'])
      end

      def stop_for_product?(parameter, stop_types)
        parameter.is_a?(Hash) && parameter['product_code'] == @product_code &&
          stop_types.include?(parameter['condition_type'])
      end
    end
  end
end
