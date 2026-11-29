#!/usr/bin/env ruby
# frozen_string_literal: true

require 'date'
require 'dotenv'
require_relative '../lib/financial_data_client'

def latest_closes(rows, symbol)
  rows.filter_map do |row|
    close = row['close']
    next unless row['trading_symbol'] == symbol && close.is_a?(Numeric) && close.finite?

    [Date.iso8601(row['date'].to_s), close]
  rescue Date::Error
    nil
  end.uniq(&:first).sort_by(&:first).last(2)
end

def print_closes(client, commodity)
  symbol = commodity.fetch('trading_symbol')
  previous, latest = latest_closes(client.commodity_prices(symbol), symbol)
  unless latest
    warn "#{symbol} has fewer than two dated closes"
    return false
  end

  change = (latest.last - previous.last).fdiv(previous.last) * 100 unless previous.last.zero?
  percentage = change ? format(' (%+.2f%%)', change) : ''
  puts "#{symbol} #{commodity.fetch('description')} | #{latest.join(' ')} | #{previous.join(' ')}#{percentage}"
  true
end

def print_commodities(client)
  symbols = %w[BZ GC PL PA]
  nickel, others = client.commodity_symbols.partition { |row| row['description'].to_s.match?(/\bnickel\b/i) }
  commodities = others.select { |row| symbols.include?(row['trading_symbol']) }
  missing = symbols - commodities.map { |row| row['trading_symbol'] }
  warn "Missing from catalog: #{missing.join(', ')}" unless missing.empty?
  puts 'Nickel is absent from the commodity catalog' if nickel.empty?

  successes = (commodities + nickel).map { |commodity| print_closes(client, commodity) }
  !successes.empty? && successes.all?
end

begin
  Dotenv.load(File.expand_path('../.env', __dir__))
  exit(print_commodities(TradingLogic::FinancialDataClient.new))
rescue TradingLogic::FinancialDataClient::Unavailable => e
  abort e.message
end
