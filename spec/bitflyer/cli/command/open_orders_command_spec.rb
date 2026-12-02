require 'spec_helper'

describe OpenOrdersCommand do
  let(:client) { stub_persistent_client }
  let(:parent_query) { { product_code: 'FX_BTC_JPY', parent_order_state: 'ACTIVE', count: 100 } }

  it 'lists active child orders and parent strategies with their cancellation IDs' do
    stub_responses(client, child_orders: [{
      'child_order_id' => 'JOR-partial', 'child_order_type' => 'LIMIT', 'side' => 'BUY',
      'price' => 30_000, 'size' => 0.1, 'executed_size' => 0.06, 'outstanding_size' => 0.04
    }], parent_orders: [{
      'parent_order_id' => 'JCO-strategy', 'parent_order_type' => 'IFDOCO',
      'parent_order_date' => '2025-01-01T00:00:00'
    }])

    expect { described_class.new.run }.to output(<<~OUTPUT).to_stdout
      Child orders
      Order ID | Type | Side | Price (JPY) | Remaining size (BTC)
      JOR-partial | LIMIT | BUY | 30000 | 0.04
      Parent strategies
      Order ID | Strategy type | Order date
      JCO-strategy | IFDOCO | 2025-01-01T00:00:00
    OUTPUT
    expect(client).to have_received(:child_orders).with(product_code: 'FX_BTC_JPY', child_order_state: 'ACTIVE')
    expect(client).to have_received(:parent_orders).with(**parent_query, before: nil).once
  end

  it 'escapes terminal controls in child and parent rows' do
    stub_responses(client, child_orders: [{
      'child_order_id' => "JOR-\rchild", 'child_order_type' => 'LIMIT', 'side' => "BUY\e",
      'price' => 30_000, 'outstanding_size' => 0.04
    }], parent_orders: [{
      'parent_order_id' => "JCO-\nparent", 'parent_order_type' => 'STOP',
      'parent_order_date' => '2025-01-01T00:00:00'
    }])

    expect { described_class.new.run }.to output(<<~'OUTPUT').to_stdout
      Child orders
      Order ID | Type | Side | Price (JPY) | Remaining size (BTC)
      JOR-\rchild | LIMIT | BUY\e | 30000 | 0.04
      Parent strategies
      Order ID | Strategy type | Order date
      JCO-\nparent | STOP | 2025-01-01T00:00:00
    OUTPUT
  end

  it 'shows an empty state for each order type' do
    stub_responses(client, child_orders: [], parent_orders: [])

    expect { described_class.new.run }.to output("Child orders\nNone.\nParent strategies\nNone.\n").to_stdout
  end

  it 'reports a lookup failure instead of showing an empty list' do
    stub_responses(client, child_orders: [], parent_orders: { 'status' => -1, 'error_message' => 'Permission denied' })

    expect { described_class.new.run }.to raise_error(described_class::LookupFailed, /parent orders.*Permission denied/)
    expect(client).to have_received(:close).once
  end

  context 'when the first parent page is full' do
    let(:first_page) { 101.downto(2).map { |id| parent_order(id) } }

    before do
      stub_responses(client, child_orders: [])
      allow(client).to receive(:parent_orders).with(**parent_query, before: nil).and_return(first_page)
    end

    it 'lists all 101 strategies across both pages' do
      allow(client).to receive(:parent_orders).with(**parent_query, before: 2).and_return([parent_order(1)])
      expected_rows = 101.downto(1).map { |id| "JCO-#{id} | STOP | 2025-01-01T00:00:00" }
      headings = ['Child orders', 'None.', 'Parent strategies', 'Order ID | Strategy type | Order date']

      expect { described_class.new.run }.to output((headings + expected_rows).join("\n") + "\n").to_stdout
    end

    it 'reports a failed second request without printing a partial listing' do
      allow(client).to receive(:parent_orders).with(**parent_query, before: 2).and_raise(Timeout::Error, 'Timed out')

      expect_parent_lookup_failure(/Could not list parent orders.*Timed out/)
    end

    it 'rejects a second page that does not respect the cursor' do
      allow(client).to receive(:parent_orders).with(**parent_query, before: 2).and_return([parent_order(2)])

      expect_parent_lookup_failure(/Could not list parent orders.*pagination cursor/)
    end

    def parent_order(id)
      { 'id' => id, 'parent_order_id' => "JCO-#{id}", 'parent_order_type' => 'STOP',
        'parent_order_date' => '2025-01-01T00:00:00' }
    end

    def expect_parent_lookup_failure(message)
      expect do
        expect { described_class.new.run }.to raise_error(described_class::LookupFailed, message)
      end.to output('').to_stdout
      expect(client).to have_received(:close).once
    end
  end
end
