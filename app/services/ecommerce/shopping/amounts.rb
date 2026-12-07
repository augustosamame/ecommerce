module Ecommerce
  module Shopping
    # Catalog prices are stored as USD-magnitude amounts (see
    # Ecommerce::Province.shipping_quote_usd and Api::V1 session_price). The
    # WhatsApp shopper calculates in USD and shows PEN at the store's
    # exchange_rate Control, like the web in PEN mode.
    module Amounts
      module_function

      def exchange_rate
        rate = Ecommerce::Control.get_control_value("exchange_rate").to_f
        rate > 0 ? rate : 3.8
      end

      def usd_cents(usd)
        (usd.to_d * 100).round.to_i
      end

      def pen_cents(usd, rate = exchange_rate)
        (usd.to_d * rate.to_d * 100).round.to_i
      end

      def amount(usd, rate = exchange_rate)
        {
          usd_cents: usd_cents(usd),
          pen_cents: pen_cents(usd, rate),
          display: display_pen(pen_cents(usd, rate))
        }
      end

      def display_pen(pen_cents)
        negative = pen_cents.to_i < 0
        value = format("%.2f", pen_cents.to_i.abs / 100.0)
        whole, decimals = value.split(".")
        whole = whole.reverse.scan(/\d{1,3}/).join(",").reverse
        "#{negative ? '−' : ''}S/ #{whole}.#{decimals}"
      end
    end
  end
end
