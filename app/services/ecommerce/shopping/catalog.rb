module Ecommerce
  module Shopping
    # Everything in stock, one short row per product, for the bot's product
    # matcher: it reads the whole list to find what a customer means. Prices
    # and offers here only narrow the list; the cards the customer sees come
    # from ProductSearch (ids:), priced for them at that moment.
    class Catalog
      DESCRIPTION_LENGTH = 160

      def self.rows
        new.rows
      end

      def rows
        rate = Ecommerce::Shopping::Amounts.exchange_rate
        combo_ids = Ecommerce::ComboDiscount.active.pluck(:product_id_1).to_set
        Ecommerce::Product.active.in_stock.includes(:translations, :brand, :categories).order(:id).map do |product|
          texts = product.translations.index_by { |t| t.locale.to_s }
          es, en = texts["es-PE"], texts["en-PE"]
          {
            id: product.id,
            name_es: es&.name.to_s.squish.presence || en&.name.to_s.squish,
            name_en: en&.name.to_s.squish.presence || es&.name.to_s.squish,
            description: plain(es&.short_description.presence || en&.short_description),
            brand: product.brand&.name,
            country: product.country,
            categories: product.categories.map(&:name),
            price_pen: (product.current_price(nil).to_f * rate).round(2),
            on_offer: combo_ids.include?(product.id) || product.promoted?
          }
        end
      end

      private

      def plain(html)
        ActionView::Base.full_sanitizer.sanitize(html.to_s).squish.first(DESCRIPTION_LENGTH)
      end
    end
  end
end
