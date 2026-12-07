module Ecommerce
  module Shopping
    # Product data for WhatsApp cards and the bot. Prices follow the same
    # rules as the cart (Product#current_price: pricelists, discount groups,
    # discounted prices) so a card never shows a price the cart won't charge.
    class ProductPresenter
      STORE_URL = -> { ENV.fetch("SHOPPING_STORE_URL", "https://expatshop.pe") }

      def self.image_url(product)
        url = product.image.try(:medium_400).try(:url) || product.image.try(:url)
        return nil if url.blank?
        url.start_with?("http") ? url : "#{STORE_URL.call}#{url}"
      end

      def initialize(user: nil, platform: :whatsapp, locale: I18n.locale, rate: Ecommerce::Shopping::Amounts.exchange_rate)
        @user = user
        @platform = platform.to_s
        @locale = locale
        @rate = rate
      end

      def card(product)
        Globalize.with_locale(@locale) do
          price = product.current_price(@user).to_f
          regular = product.price.to_f
          {
            id: product.id,
            name: product.name,
            short_description: product.short_description.to_s.strip.presence,
            image_url: self.class.image_url(product),
            price: Ecommerce::Shopping::Amounts.amount(price, @rate),
            regular_price: regular > price ? Ecommerce::Shopping::Amounts.amount(regular, @rate) : nil,
            promo_label: promo_label(product, price, regular),
            quantity_offers: quantity_offers(product),
            in_stock: !product.stockable || product.total_quantity.to_i > 0,
            stock: product.stockable ? product.total_quantity.to_i : nil,
            categories: product.category_list,
            brand: product.brand&.name,
            url: "#{STORE_URL.call}/store/products/#{product.permalink}"
          }
        end
      end

      def detail(product)
        card(product).merge(
          description: ActionView::Base.full_sanitizer.sanitize(product.description.to_s).squish.first(900),
          weight_kg: product.weight.to_f,
          country: product.country
        )
      end

      private

      # Quantities that unlock a combo on this product alone ("3 · 10% off"),
      # so the bot can offer them as quantity buttons.
      def quantity_offers(product)
        Ecommerce::ComboDiscount.active.where(product_id_1: product.id).where("product_id_2 IS NULL OR product_id_2 = product_id_1")
          .where(qty_product_1: 2..6).order(:qty_product_1).limit(2).map do |combo|
          quantity = combo.qty_product_1 + (combo.product_id_2.present? ? combo.qty_product_2.to_i : 0)
          { quantity: quantity, label: (en? ? combo.description_en : combo.description_es).to_s.strip.first(30) }
        end
      end

      def en?
        @locale.to_s.start_with?("en")
      end

      # One short label for the card: the product's own callout first, then a
      # combo it triggers, then a per-product coupon, then the plain discount.
      def promo_label(product, price, regular)
        if product.show_callout
          label = en? ? product.callout_label_en : product.collout_label_es
          return label.strip if label.present?
        end

        combo = Ecommerce::ComboDiscount.active.where(product_id_1: product.id).order(:id).first
        if combo
          text = en? ? combo.description_en : combo.description_es
          return text.strip.first(40) if text.present?
        end

        coupon = Ecommerce::Coupon.active.where(coupon_type: Ecommerce::Coupon.coupon_types[:percentage_discount_per_product], always_on_active: true, whatsapp_enabled: true)
          .joins(:products).where(ecommerce_products: { id: product.id })
          .where("start_date IS NULL OR start_date <= ?", Time.current)
          .where("end_date IS NULL OR end_date >= ?", Time.current).first
        return "-#{coupon.discount_percentage_decimal.to_f.round}%" if coupon

        return "-#{(((regular - price) / regular) * 100).round}%" if regular > 0 && regular > price
        nil
      end
    end
  end
end
