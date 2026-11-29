require 'spec_helper'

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

    it 'fails before writing CSV when a short page includes the request cursor' do
      first_page = (101..200).reverse_each.map { |id| fill(id, '2025-01-02T00:00:00') }
      last_page = [first_page.last, fill(100, '2025-01-01T00:00:00')]
      allow(client).to receive(:executions).and_return(first_page)
      allow(client).to receive(:executions).with(hash_including(before: 101)).and_return(last_page)

      Dir.mktmpdir do |directory|
        path = File.join(directory, 'executions.csv')

        expect { described_class.new.run(all: true, export: path) }
          .to raise_error(described_class::LookupFailed, 'Could not paginate account executions.')
        expect(File.exist?(path)).to be false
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
    let(:export_fill) do
      {
        'exec_date' => '2025-01-01T00:00:00', 'side' => 'SELL', 'price' => 30_000, 'size' => 0.01,
        'commission' => 0, 'child_order_id' => 'JOR-order', 'child_order_acceptance_id' => 'JRF-accepted'
      }
    end

    around do |example|
      previous_umask = File.umask(0o022)
      example.run
    ensure
      File.umask(previous_umask)
    end

    { 'creates' => false, 'replaces' => true }.each do |action, existing|
      it "#{action} a private CSV with the expected header and fill" do
        stub_responses(client, executions: [export_fill])

        Dir.mktmpdir do |directory|
          path = File.join(directory, 'executions.csv')
          if existing
            File.write(path, "old,contents\n")
            File.chmod(0o644, path)
            old_inode = File.stat(path).ino
          end

          expect { described_class.new.run(export: path) }.to output("Exported 1 execution to #{path}.\n").to_stdout

          stat = File.stat(path)
          expect(stat.mode & 0o777).to eq(0o600)
          expect(stat.ino).not_to eq(old_inode) if existing
          expect(CSV.read(path)).to eq([
            ['Execution time', 'Side', 'Price (JPY)', 'Size (BTC)', 'Commission', 'Child order ID', 'Acceptance ID'],
            ['2025-01-01T00:00:00', 'SELL', '30000', '0.01', '0', 'JOR-order', 'JRF-accepted']
          ])
        end
      end
    end

    it 'creates a header-only CSV when no executions are found' do
      stub_responses(client, executions: [])

      Dir.mktmpdir do |directory|
        path = File.join(directory, 'executions.csv')

        expect { described_class.new.run(export: path) }.to output("Exported 0 executions to #{path}.\n").to_stdout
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

        expect { described_class.new.run(child_order_id: 'JOR-empty', export: path) }
          .to output("Exported 0 executions to #{path}.\n").to_stdout
        expect(CSV.read(path)).to eq([described_class::CSV_HEADER])
      end
    end

    it 'preserves the destination and removes the temporary file when CSV writing fails' do
      stub_responses(client, executions: [export_fill])
      csv = instance_double(CSV)
      allow(CSV).to receive(:new).and_return(csv)
      allow(csv).to receive(:<<).with(described_class::CSV_HEADER)
      allow(csv).to receive(:<<).with(export_fill.values_at(*described_class::FIELDS)).and_raise(Errno::ENOSPC)

      Dir.mktmpdir do |directory|
        path = File.join(directory, 'executions.csv')
        File.write(path, "previous export\n")

        expect { described_class.new.run(export: path) }
          .to raise_error(described_class::ExportFailed, "Could not export executions to #{path}: #{Errno::ENOSPC.new.message}")
        expect(File.read(path)).to eq("previous export\n")
        expect(Dir.children(directory)).to eq(['executions.csv'])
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
