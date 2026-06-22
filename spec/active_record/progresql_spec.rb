# frozen_string_literal: true

require 'spec_helper'

describe ActiveRecord::Progresql do
  it 'has a semantic version number' do
    expect(ActiveRecord::Progresql::VERSION).to be_a(String)
    expect(ActiveRecord::Progresql::VERSION).to match(/\A\d+\.\d+\.\d+/)
  end

  it 'defines an Error base class' do
    expect(ActiveRecord::Progresql::Error).to be < StandardError
  end
end
