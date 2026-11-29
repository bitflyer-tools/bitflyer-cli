require 'spec_helper'
require 'weakref'

describe ExecutionsCommand do
  let(:client) { stub_persistent_client }

  it 'prints each fill on a separate row when looking up a child order' do
    fill = {
      'exec_date' => '2025-01-01T00:00:00.123', 'side' => 'SELL', 'price' => 30_000, 'size' => 0.01,
      'commission' => 0, 'child_order_id' => 'JOR-order', 'child_order_acceptance_id' => 'JRF-accepted'
    }
    stub_responses(client, executions: [fill, fill.merge(
      'exec_date' => '2025-01-01T00:00:01.456', 'price' => 30_100, 'size' => 0.02, 'commission' => 0.001
    )])

    expect { described_class.new.run(child_order_id: 'JOR-order') }.to output(<<~OUTPUT).to_stdout
      Execution time | Side | Price (JPY) | Size (BTC) | Commission | Child order ID | Acceptance ID
      2025-01-01T00:00:00.123 | SELL | 30000 | 0.01 | 0 | JOR-order | JRF-accepted
      2025-01-01T00:00:01.456 | SELL | 30100 | 0.02 | 0.001 | JOR-order | JRF-accepted
    OUTPUT
    expect(client).to have_received(:executions).with(product_code: 'FX_BTC_JPY', count: 100, child_order_id: 'JOR-order').once
  end

  it 'escapes terminal controls while preserving ordinary field text' do
    stub_responses(client, executions: [{
      'exec_date' => '2025-01-01T00:00:00', 'side' => 'SELL', 'price' => 30_000, 'size' => 0.01,
      'commission' => 0, 'child_order_id' => "JOR-\r注文\n", 'child_order_acceptance_id' => "JRF-\e[2J\u009B"
    }])

    expect { described_class.new.run }.to output(<<~'OUTPUT').to_stdout
      Execution time | Side | Price (JPY) | Size (BTC) | Commission | Child order ID | Acceptance ID
      2025-01-01T00:00:00 | SELL | 30000 | 0.01 | 0 | JOR-\r注文\n | JRF-\e[2J\u009B
    OUTPUT
  end

  it 'requests one bounded page of account executions by default' do
    stub_responses(client, executions: [])

    expect { described_class.new.run }.to output("No executions found.\n").to_stdout
    expect(client).to have_received(:executions).with(product_code: 'FX_BTC_JPY', count: 100).once
  end

  it 'rejects two filters before creating a private client' do
    expect(Bitflyer::Cli::PersistentHTTPClient).not_to receive(:new)

    expect { described_class.new.run(child_order_id: 'JOR-order', child_order_acceptance_id: 'JRF-accepted') }
      .to raise_error(described_class::LookupFailed, /Specify only one/)
  end

  it 'reports an unexpected response as a lookup failure' do
    stub_responses(client, executions: 'Service unavailable')

    expect { described_class.new.run }
      .to raise_error(described_class::LookupFailed, /Unexpected response from bitFlyer/)
  end

  it 'reports a network timeout as a lookup failure' do
    allow(client).to receive(:executions).and_raise(Net::ReadTimeout)

    expect { described_class.new.run }.to raise_error(described_class::LookupFailed, /Could not list executions/)
  end

  describe 'with all: true' do
    def fill(id, exec_date)
      {
        'id' => id, 'exec_date' => exec_date, 'side' => 'SELL', 'price' => 30_000, 'size' => 0.01,
        'commission' => 0, 'child_order_id' => 'JOR-order', 'child_order_acceptance_id' => 'JRF-accepted'
      }
    end

    it 'pages backward through the full history until a short page comes back' do
      first_page = Array.new(described_class::PAGE_SIZE) { |i| fill(200 - i, "2025-01-02T00:00:#{format('%02d', i)}") }
      last_page = [fill(50, '2025-01-01T00:00:00')]
      allow(client).to receive(:executions).and_return(first_page, last_page)

      expect { described_class.new.run(all: true) }.to output(/#{Regexp.escape(described_class::HEADER)}/).to_stdout

      expect(client).to have_received(:executions).with(product_code: 'FX_BTC_JPY', count: 100).once
      expect(client).to have_received(:executions)
        .with(product_code: 'FX_BTC_JPY', count: 100, before: 101).once
    end

    it 'raises when the pagination cursor fails to move backward' do
      stuck_page = Array.new(described_class::PAGE_SIZE) { fill(1, '2025-01-01T00:00:00') }
      allow(client).to receive(:executions).and_return(stuck_page)

      expect { described_class.new.run(all: true) }
        .to raise_error(described_class::LookupFailed, /Could not paginate account executions/)
    end

    context 'when exporting' do
      let(:first_page) { Array.new(described_class::PAGE_SIZE) { |i| fill(200 - i, '2025-01-01T00:00:00') } }
      let(:directory) { Dir.mktmpdir }
      let(:path) { File.join(directory, 'executions.csv') }

      after { FileUtils.remove_entry(directory) }

      it 'releases parsed rows between requests and exports 99,900 fills in exchange order' do
        previous_row = nil
        allow(client).to receive(:executions) do |**filters|
          before = filters.fetch(:before, 99_901)
          if [99_801, 1].include?(before)
            GC.start
            expect(previous_row.weakref_alive?).to be_falsey
          end
          page = (before - 1).downto([before - 100, 1].max).map do |id|
            fill(id, '2025-01-01T00:00:00').merge('price' => id)
          end
          previous_row = WeakRef.new(page.last) unless page.empty?
          page
        end
        File.write(path, 'previous export')

        expect { described_class.new.run(all: true, export: path) }
          .to output("Exported 99900 executions to #{path}.\n").to_stdout
        CSV.open(path) do |csv|
          expect(csv.shift).to eq(described_class::CSV_HEADER)
          expect(csv.map { |row| row[2].to_i }).to eq(99_900.downto(1).to_a)
        end
        expect(Dir.children(directory)).to eq(['executions.csv'])
      end

      it 'preserves the existing CSV permissions when replacing it' do
        stub_responses(client, executions: [fill(1, '2025-01-01T00:00:00')])
        File.write(path, 'previous export')
        File.chmod(0o664, path)

        expect { described_class.new.run(all: true, export: path) }.to output(/Exported 1 execution/).to_stdout
        expect(File.stat(path).mode & 0o777).to eq(0o664)
      end

      it 'keeps a read-only destination and removes the temporary CSV' do
        skip 'Root can write to read-only files' if Process.euid.zero?

        stub_responses(client, executions: [fill(1, '2025-01-01T00:00:00')])
        File.write(path, 'previous export')
        File.chmod(0o444, path)
        original = File.stat(path)

        expect { described_class.new.run(all: true, export: path) }.to raise_error(Errno::EACCES)
        expect(File.read(path)).to eq('previous export')
        expect(File.stat(path)).to have_attributes(ino: original.ino, mode: original.mode)
        expect(Dir.children(directory)).to eq(['executions.csv'])
      end

      context 'when the destination is a symbolic link' do
        let(:relative_target) { 'history/fills.csv' }
        let(:target) { File.join(directory, relative_target) }

        before do
          Dir.mkdir(File.dirname(target))
          File.symlink(relative_target, path)
        end

        it 'updates the target CSV and preserves its permissions and the link' do
          stub_responses(client, executions: [fill(1, '2025-01-01T00:00:00')])
          File.write(target, 'previous export')
          File.chmod(0o664, target)

          expect { described_class.new.run(all: true, export: path) }
            .to output("Exported 1 execution to #{path}.\n").to_stdout
          expect(File.readlink(path)).to eq(relative_target)
          expect(CSV.read(target).map(&:first)).to eq(['Execution time', '2025-01-01T00:00:00'])
          expect(File.stat(target).mode & 0o777).to eq(0o664)
        end

        it 'creates a missing target and preserves the link' do
          stub_responses(client, executions: [fill(1, '2025-01-01T00:00:00')])

          expect { described_class.new.run(all: true, export: path) }.to output(/Exported 1 execution/).to_stdout
          expect(File.readlink(path)).to eq(relative_target)
          expect(CSV.read(target).size).to eq(2)
        end

        it 'preserves the link and target when a later request fails' do
          allow(client).to receive(:executions).and_return(first_page)
          allow(client).to receive(:executions).with(hash_including(before: 101)).and_raise(Net::ReadTimeout)
          File.write(target, 'previous export')

          expect { described_class.new.run(all: true, export: path) }.to raise_error(described_class::LookupFailed)
          expect(File.readlink(path)).to eq(relative_target)
          expect(File.read(target)).to eq('previous export')
          expect(Dir.children(File.dirname(target))).to eq(['fills.csv'])
        end
      end

      it 'keeps the temporary CSV private and applies umask when publishing a new CSV' do
        previous_umask = File.umask(0o027)
        allow(client).to receive(:executions) do
          temporary_path = File.join(directory, Dir.children(directory).fetch(0))
          expect(File.stat(temporary_path).mode & 0o777).to eq(0o600)
          expect(File).not_to exist(path)
          [fill(1, '2025-01-01T00:00:00')]
        end

        expect { described_class.new.run(all: true, export: path) }.to output(/Exported 1 execution/).to_stdout
        expect(File.stat(path).mode & 0o777).to eq(0o640)
      ensure
        File.umask(previous_umask)
      end

      {
        'a malformed page' => /Unexpected response/,
        'a stalled cursor' => /Could not paginate/,
        'a transport failure' => /Could not list executions/,
        'the request limit' => /Exceeded the 1-page request limit/
      }.each do |failure, message|
        it "preserves an existing destination and leaves no partial CSV after #{failure}" do
          allow(client).to receive(:executions).with(product_code: 'FX_BTC_JPY', count: 100).and_return(first_page)
          next_page = allow(client).to receive(:executions).with(product_code: 'FX_BTC_JPY', count: 100, before: 101)
          case failure
          when 'a malformed page' then next_page.and_return([fill(100, nil)])
          when 'a stalled cursor' then next_page.and_return(first_page)
          when 'a transport failure' then next_page.and_raise(Net::ReadTimeout)
          when 'the request limit' then stub_const('ExecutionsCommand::MAX_PAGES', 1)
          end
          File.write(path, 'previous export')

          expect { described_class.new.run(all: true, export: path) }.to raise_error(described_class::LookupFailed, message)
          expect(File.read(path)).to eq('previous export')
          expect(Dir.children(directory)).to eq(['executions.csv'])
        end
      end
    end

    it 'leaves no CSV when a short page includes the request cursor' do
      first_page = (101..200).reverse_each.map { |id| fill(id, '2025-01-02T00:00:00') }
      last_page = [first_page.last, fill(100, '2025-01-01T00:00:00')]
      allow(client).to receive(:executions).and_return(first_page)
      allow(client).to receive(:executions).with(hash_including(before: 101)).and_return(last_page)

      Dir.mktmpdir do |directory|
        path = File.join(directory, 'executions.csv')

        expect { described_class.new.run(all: true, export: path) }
          .to raise_error(described_class::LookupFailed, 'Could not paginate account executions.')
        expect(Dir.children(directory)).to be_empty
      end
    end

    it 'stops requesting pages at the request limit' do
      stub_const('ExecutionsCommand::MAX_PAGES', 1)
      page = (1..100).map { |id| fill(id, '2025-01-01T00:00:00') }
      allow(client).to receive(:executions).and_return(page)

      expect { described_class.new.run(all: true) }
        .to raise_error(described_class::LookupFailed, /Exceeded the 1-page request limit/)
      expect(client).to have_received(:executions).once
    end
  end

  describe 'with export:' do
    it 'writes a single page as CSV instead of printing a table' do
      fill = {
        'exec_date' => '2025-01-01T00:00:00', 'side' => 'SELL', 'price' => 30_000, 'size' => 0.01,
        'commission' => 0, 'child_order_id' => 'JOR-order', 'child_order_acceptance_id' => 'JRF-accepted'
      }
      stub_responses(client, executions: [fill])

      Dir.mktmpdir do |directory|
        path = File.join(directory, 'executions.csv')

        expect { described_class.new.run(export: path) }.to output(/Exported 1 execution to #{Regexp.escape(path)}/).to_stdout

        expect(CSV.read(path)).to eq([
          described_class::CSV_HEADER,
          ['2025-01-01T00:00:00', 'SELL', '30000', '0.01', '0', 'JOR-order', 'JRF-accepted']
        ])
      end
    end

    { 'a single page' => false, 'the full history' => true }.each do |mode, all|
      context "when exporting #{mode}" do
        it 'creates a header-only CSV when no executions are found' do
          stub_responses(client, executions: [])

          Dir.mktmpdir do |directory|
            path = File.join(directory, 'executions.csv')

            expect { described_class.new.run(all: all, export: path) }
              .to output("Exported 0 executions to #{path}.\n").to_stdout
            expect(CSV.read(path)).to eq([described_class::CSV_HEADER])
          end
        end

        it 'replaces stale rows when the requested child order has no fills' do
          stub_responses(client, executions: [])

          Dir.mktmpdir do |directory|
            path = File.join(directory, 'executions.csv')
            CSV.open(path, 'w') do |csv|
              csv << described_class::CSV_HEADER
              csv << ['2025-01-01T00:00:00', 'SELL', '30000', '0.01', '0', 'JOR-order', 'JRF-accepted']
            end

            expect { described_class.new.run(all: all, child_order_id: 'JOR-empty', export: path) }
              .to output("Exported 0 executions to #{path}.\n").to_stdout
            expect(CSV.read(path)).to eq([described_class::CSV_HEADER])
            expect(Dir.children(directory)).to eq(['executions.csv'])
          end
        end
      end
    end

    it 'preserves the destination when the lookup fails' do
      allow(client).to receive(:executions).and_raise(Net::ReadTimeout)

      Dir.mktmpdir do |directory|
        path = File.join(directory, 'executions.csv')
        original = "previous export\n"
        File.write(path, original)

        expect { described_class.new.run(export: path) }.to raise_error(described_class::LookupFailed)
        expect(File.read(path)).to eq(original)
      end
    end
  end
end
