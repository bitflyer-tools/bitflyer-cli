require 'spec_helper'

describe Bitflyer::Cli::ParentOrderLookup do
  it 'rejects a short page containing the request cursor before matching any of its rows' do
    client = stub_persistent_client
    lookup = described_class.new(client, 'FX_BTC_JPY')
    first_page = (101..200).map { |id| { 'id' => id } }
    last_page = [{ 'id' => 100 }, { 'id' => 101 }]
    query = { product_code: 'FX_BTC_JPY', parent_order_state: 'ACTIVE', count: 100 }
    allow(client).to receive(:parent_orders).with(**query, before: nil).and_return(first_page)
    allow(client).to receive(:parent_orders).with(**query, before: 101).and_return(last_page)
    visited = []

    expect do
      lookup.find_active do |order|
        visited << order
        order['id'] == 100
      end
    end.to raise_error(described_class::LookupFailed, 'Could not paginate active parent orders.')
    expect(visited).to eq(first_page)
  end
end
