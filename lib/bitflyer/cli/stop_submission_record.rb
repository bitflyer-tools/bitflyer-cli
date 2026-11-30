# frozen_string_literal: true

require 'digest'
require 'json'
require 'bitflyer/cli/durable_file'
require 'bitflyer/cli/submission_state_directory'

module Bitflyer
  module Cli
    module StopSubmissionRecord
      UNVERIFIED = 'unverified'
      COMPLETED_PREFIX = 'completed:'
      COMPLETION_NAME = /\A[0-9a-f]{64}\.completed-[0-9a-f]{64}\z/

      def self.read_file(path)
        File.read(path, mode: File::RDONLY | File::NOFOLLOW)
      rescue Errno::ENOENT
        nil
      end

      def self.parse(value)
        status, parameters = read(value)
        completed = status.start_with?(COMPLETED_PREFIX)
        [status.delete_prefix(COMPLETED_PREFIX), parameters, completed]
      end

      def self.read_completion(path, parameters)
        legacy_path = legacy_completion_path(path, parameters)
        record_path = archive_path(legacy_path)
        value = read_archive(record_path)
        record_path = legacy_path unless value
        value ||= read_file(record_path)
        return unless value

        acceptance_id, saved_parameters, completed = parse(value)
        return yield(record_path) if !completed || acceptance_id.empty? || saved_parameters != parameters

        [acceptance_id, 'COMPLETED', record_path, saved_parameters]
      end

      def self.write(path, status, parameters)
        DurableFile.replace(path, JSON.generate(status: status, parameters: parameters))
      end

      def self.archive(path, status, parameters)
        record_path = archive_path(legacy_completion_path(path, parameters))
        SubmissionStateDirectory.prepare(File.dirname(record_path))
        write(record_path, status, parameters)
      end

      def self.migrate_completions(directory, names)
        archives = names.grep(COMPLETION_NAME)
        return if archives.empty?

        SubmissionStateDirectory.prepare(File.join(directory, 'completed'))
        archives.each { |name| migrate_completion(File.join(directory, name)) }
      end

      def self.migrate_completion(legacy_path)
        value = read_file(legacy_path)
        return unless value

        record_path = archive_path(legacy_path)
        DurableFile.replace(record_path, read_file(record_path) || value)
        File.unlink(legacy_path)
      end

      def self.read_archive(path)
        directory = File.dirname(path)
        File.lstat(directory)
        SubmissionStateDirectory.prepare(directory)
        read_file(path)
      rescue Errno::ENOENT
        nil
      end

      def self.legacy_completion_path(path, parameters)
        digest = Digest::SHA256.hexdigest(parameters.map { |value| value.to_r.to_s }.to_json)
        "#{path}.completed-#{digest}"
      end

      def self.archive_path(legacy_path)
        File.join(File.dirname(legacy_path), 'completed', File.basename(legacy_path))
      end

      def self.read(value)
        return [value.strip.empty? ? UNVERIFIED : value, nil] unless value.start_with?('{')

        data = JSON.parse(value)
        status = data['status']
        return [UNVERIFIED, nil] unless status.is_a?(String) && !status.strip.empty?

        parameters = data['parameters']
        [status, (parameters if valid_parameters?(parameters))]
      rescue JSON::ParserError
        [UNVERIFIED, nil]
      end

      def self.valid_parameters?(parameters)
        parameters.is_a?(Array) && parameters.size == 2 &&
          parameters.all? { |value| value.is_a?(Numeric) && value.finite? && value.positive? }
      end

      private_class_method :migrate_completion, :read_archive, :legacy_completion_path, :archive_path, :read,
                           :valid_parameters?
    end
  end
end
