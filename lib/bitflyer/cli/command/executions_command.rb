# frozen_string_literal: true

require 'csv'
require 'tempfile'
require 'bitflyer/cli/before_pagination'
require 'bitflyer/cli/has_http_client'
require 'bitflyer/cli/persistent_http_client'
require 'bitflyer/cli/terminal_text'

class ExecutionsCommand # rubocop:disable Metrics/ClassLength
  include HasHTTPClient

  class LookupFailed < StandardError; end

  PAGE_SIZE = 100
  MAX_PAGES = 1_000
  HEADER = 'Execution time | Side | Price (JPY) | Size (BTC) | Commission | Child order ID | Acceptance ID'
  CSV_HEADER = ['Execution time', 'Side', 'Price (JPY)', 'Size (BTC)', 'Commission', 'Child order ID',
                'Acceptance ID'].freeze
  FIELDS = %w[exec_date side price size commission child_order_id child_order_acceptance_id].freeze

  def run(child_order_id: nil, child_order_acceptance_id: nil, all: false, export: nil)
    filters = { child_order_id: child_order_id, child_order_acceptance_id: child_order_acceptance_id }.compact
    raise LookupFailed, 'Specify only one of --child-order-id and --child-order-acceptance-id.' if filters.size > 1
    return export_all_csv(filters, export) if all && export

    executions = all ? fetch_all_executions(filters) : fetch_executions(filters)
    return export_csv(executions, export) if export

    print_table(executions)
  ensure
    close_persistent_http_client
  end

  private

  def print_table(executions)
    return puts 'No executions found.' if executions.empty?

    rows = executions.map { |execution| Bitflyer::Cli::TerminalText.escape(execution.values_at(*FIELDS).join(' | ')) }
    puts HEADER, rows
  end

  def export_csv(executions, path)
    CSV.open(path, 'w') do |csv|
      csv << CSV_HEADER
      write_rows(csv, executions)
    end
    print_export_count(executions.size, path)
  end

  def export_all_csv(filters, path)
    destination = File.symlink?(path) ? File.realdirpath(path) : path
    count = Tempfile.create('executions-', File.dirname(destination)) do |file|
      count = write_execution_pages(CSV.new(file), filters)

      file.close
      File.chmod(export_mode(destination), file.path)
      File.rename(file.path, destination)
      count
    end
    print_export_count(count, path)
  end

  def export_mode(path)
    mode = File.stat(path).mode
    raise Errno::EACCES, path unless File.writable?(path)

    mode & 0o7777
  rescue Errno::ENOENT
    0o666 & ~File.umask
  end

  def write_execution_pages(csv, filters)
    csv << CSV_HEADER
    count = 0
    each_execution_page(filters) { |page| count += write_rows(csv, page).size }
    count
  end

  def write_rows(csv, executions)
    executions.each { |execution| csv << execution.values_at(*FIELDS) }
  end

  def print_export_count(count, path)
    puts "Exported #{count} execution#{'s' unless count == 1} to #{path}."
  end

  def fetch_executions(filters)
    response = executions_page(filters)
    return response if response.is_a?(Array) && response.all? { |execution| complete_execution?(execution) }

    raise_lookup_failed(response)
  end

  def fetch_all_executions(filters)
    executions = []
    each_execution_page(filters) { |page| executions.concat(page) }
    executions
  end

  def each_execution_page(filters, &block)
    before = nil
    MAX_PAGES.times do
      before = process_execution_page(filters, before, &block)
      return unless before
    end
    raise LookupFailed, "Could not list executions. Exceeded the #{MAX_PAGES}-page request limit."
  end

  def process_execution_page(filters, before)
    page = fetch_executions(filters.merge(before: before).compact)
    cursor = next_cursor(page, before)
    yield page
    cursor
  end

  def next_cursor(page, before)
    Bitflyer::Cli::BeforePagination.next_cursor(page, before: before, page_size: PAGE_SIZE)
  rescue Bitflyer::Cli::BeforePagination::InvalidPage
    raise LookupFailed, 'Could not paginate account executions.'
  end

  def executions_page(filters)
    persistent_http_client.executions(product_code: 'FX_BTC_JPY', count: PAGE_SIZE, **filters)
  rescue Bitflyer::Cli::PersistentHTTPClient::GetResponseError => e
    raise_lookup_failed(e.body, fallback: e.message)
  rescue *Bitflyer::Cli::PersistentHTTPClient::COMMUNICATION_ERRORS, Net::ProtocolError, TypeError => e
    raise_lookup_failed(nil, fallback: e.message)
  end

  def raise_lookup_failed(response, fallback: 'Unexpected response from bitFlyer.')
    message = response['error_message'].to_s if response.is_a?(Hash)
    detail = message.to_s.empty? ? fallback : message
    raise LookupFailed, "Could not list executions. #{Bitflyer::Cli::TerminalText.escape(detail)}"
  end

  def complete_execution?(execution)
    return false unless execution.is_a?(Hash)

    execution.values_at(*FIELDS).all? { |value| !value.nil? && !(value.is_a?(String) && value.strip.empty?) }
  end
end
