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
      def initialize(client, product_code)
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
        SubmissionStateDirectory.prepare(directory)
        Dir.children(directory).grep(/\A[0-9a-f]{64}\z/).each do |name|
          path = File.join(directory, name)
          value = StopSubmissionRecord.read_file(path)
          next unless value && StopSubmissionRecord.parse(value).first == StopSubmissionRecord::UNVERIFIED

          raise Thor::Error, 'A protective stop submission is unverified. Reconcile it before counter trading. ' \
                             "Submission record: #{TerminalText.escape(path)}"
        end
      end

      def protective_stop?(order, offset_side)
        case ActiveStopClassifier.from_list(order, offset_side)
        when :not_stop, :opposite_side then false
        when :same_side then true
        else
          parameter = @classifier.resolve(order)
          parameter ? parameter['side'] == offset_side : false
        end
      end

      def order_identifier(order)
        id = order.values_at('parent_order_id', 'parent_order_acceptance_id').find do |value|
          value.is_a?(String) && !value.strip.empty?
        end
        " (#{TerminalText.escape(id)})" if id
      end
    end
  end
end
