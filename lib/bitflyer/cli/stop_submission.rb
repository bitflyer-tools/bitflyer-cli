# frozen_string_literal: true

require 'digest'
require 'json'
require 'bitflyer/cli/order_rejected'
require 'bitflyer/cli/stop_submission_history'
require 'bitflyer/cli/stop_submission_record'
require 'bitflyer/cli/submission_state_directory'
require 'bitflyer/cli/terminal_text'

module Bitflyer
  module Cli
    class StopSubmission
      class Unverified < StandardError; end

      UNVERIFIED = StopSubmissionRecord::UNVERIFIED
      LOCK_COUNT = 64
      ACCEPTANCE_ID = StopSubmissionHistory::ACCEPTANCE_ID
      # Scope records and lock slots to account, product, and closing side only, so an
      # unresolved submission blocks resubmission regardless of trigger price or size.
      IDENTITY_FIELDS = %i[product_code condition_type side].freeze

      attr_reader :path

      def self.state_directory
        SubmissionStateDirectory.under('stops')
      end

      def initialize(api_key, stop)
        key = Digest::SHA256.hexdigest([api_key, *stop.values_at(*IDENTITY_FIELDS)].to_json)
        directory = self.class.state_directory
        @parameters = stop.values_at(:trigger_price, :size)
        @path = File.join(directory, key)
        @lock_path = File.join(directory, "slot-#{key.to_i(16) % LOCK_COUNT}.lock")
      end

      def synchronize(&)
        SubmissionStateDirectory.synchronize(@path, @lock_path, "Could not lock stop submission: #{@path}", &)
      end

      def pending
        value = StopSubmissionRecord.read_file(@path)
        StopSubmissionRecord.parse(value) if value
      end

      def reconcile(pending, lookup)
        return archived_completion unless pending

        acceptance_id, parameters, completed = pending
        return [acceptance_id, nil, nil, parameters] if acceptance_id == UNVERIFIED

        state = completed ? 'COMPLETED' : StopSubmissionHistory.terminal_state(acceptance_id, lookup, path)
        return reconcile_completion(acceptance_id, parameters, completed) if state == 'COMPLETED'
        return [acceptance_id, nil, nil, parameters] unless state

        File.unlink(path)
        archived_completion
      end

      def submit(acceptance_key, &)
        StopSubmissionRecord.write(path, UNVERIFIED, @parameters)
        record_response(receive_response(&), acceptance_key)
      end

      def raise_unverified(message, record_path = path)
        raise Unverified, "#{message}\nCheck the order in bitFlyer before retrying. " \
                          "Once you confirm the outcome, remove the unverified submission record at:\n#{record_path}"
      end

      private

      def reconcile_completion(acceptance_id, parameters, completed)
        status = "#{StopSubmissionRecord::COMPLETED_PREFIX}#{acceptance_id}"
        StopSubmissionRecord.write(path, status, parameters) unless completed
        id = TerminalText.escape(acceptance_id)
        raise_unverified("Completed stop (#{id}) has unknown parameters and requires reconciliation.") unless parameters

        return [acceptance_id, 'COMPLETED', path, parameters] if parameters == @parameters

        StopSubmissionRecord.archive(path, status, parameters)
        File.unlink(path)
        archived_completion
      end

      def archived_completion
        StopSubmissionRecord.read_completion(path, @parameters) do |record_path|
          raise_unverified('Completed stop record requires reconciliation.', record_path)
        end
      end

      def receive_response
        yield
      rescue Timeout::Error, SocketError, SystemCallError, IOError,
             OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError
        raise_unverified('Could not verify stop order acceptance due to a communication error.')
      end

      def record_response(response, acceptance_key)
        case OrderRejected.classify(response, acceptance_key)
        when :accepted
          StopSubmissionRecord.write(path, response.body.fetch(acceptance_key), @parameters)
        when :rejected
          File.unlink(path)
          OrderRejected.raise_rejection!(response.body)
        else
          raise_unverified("Could not verify stop order acceptance (HTTP #{response.status}).")
        end
      end
    end
  end
end
