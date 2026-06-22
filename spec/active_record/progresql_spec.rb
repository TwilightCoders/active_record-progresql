# frozen_string_literal: true

require 'spec_helper'

describe ActiveRecord::ProgreSQL do
  it 'has a semantic version number' do
    expect(ActiveRecord::ProgreSQL::VERSION).to be_a(String)
    expect(ActiveRecord::ProgreSQL::VERSION).to match(/\A\d+\.\d+\.\d+/)
  end

  it 'defines an Error base class' do
    expect(ActiveRecord::ProgreSQL::Error).to be < StandardError
  end
end
