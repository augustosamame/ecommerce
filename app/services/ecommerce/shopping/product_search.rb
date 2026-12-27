module Ecommerce
  module Shopping
    # Product search for the bot. Only active, in-stock products. Ranked so the
    # first cards are the best bets: name match, then an active promotion,
    # then margin, then brands the customer bought before.
    class ProductSearch
      MAX_LIMIT = 10

      def self.call(**kwargs)
        new(**kwargs).call
      end

      # The store page of the category a search term names ("vino",
      # "detergente", "wine"), so the bot can send the link to see them all:
      # { id:, name:, url: } or nil. A term no category is named after falls
      # back to the most common specific category of the products found
      # (vino → "Alcoholic Drinks"), skipping the cross-cutting ones (origin
      # houses, offers, bulk, new arrivals).
      GENERIC_CATEGORY = /\A(house of|productos? |offers|ofertas|bulk|venta por mayor|new|nuev)/i

      def self.category_link(term, cards: [], locale: I18n.locale)
        term = term.to_s.strip
        return nil if term.length < 3

        ids = Ecommerce::Category::Translation.where("name ILIKE ?", "%#{ActiveRecord::Base.sanitize_sql_like(term)}%").distinct.pluck(:ecommerce_category_id)
        ids = ids_from_cards(cards) if ids.empty?
        return nil if ids.empty?

        best = Ecommerce::Category.where(id: ids).max_by do |category|
          tag = Globalize.with_locale(Ecommerce.backoffice_default_locale) { category.name }
          Globalize.with_locale(Ecommerce.backoffice_default_locale) { Ecommerce::Product.active.tagged_with(tag, on: :categories).count }
        end
        return nil unless best

        name = Globalize.with_locale(locale) { best.name }.presence || Globalize.with_locale(Ecommerce.backoffice_default_locale) { best.name }
        { id: best.id, name: name.to_s.strip, url: "#{ProductPresenter::STORE_URL.call}/store/products?category_id=#{best.id}" }
      end

      def self.ids_from_cards(cards)
        counts = Array(cards).flat_map { |card| Array(card[:categories] || card["categories"]) }
                             .reject { |name| name.to_s.match?(GENERIC_CATEGORY) }.tally
        top = counts.max_by { |_, n| n }&.first
        return [] if top.nil?

        Ecommerce::Category::Translation.where(name: top).distinct.pluck(:ecommerce_category_id).first(1)
      end

      def initialize(query: nil, category: nil, min_pen: nil, max_pen: nil, limit: 6, user: nil, exclude_ids: [], deals_only: false, ids: nil, locale: I18n.locale)
        @query = query.to_s.strip
        @category = category.to_s.strip
        @min_pen = min_pen.presence&.to_f
        @max_pen = max_pen.presence&.to_f
        @limit = limit.to_i.clamp(1, MAX_LIMIT)
        @user = user
        @exclude_ids = Array(exclude_ids).map(&:to_i)
        # Products already chosen (by the bot's matcher), best first.
        @ids = ids.nil? ? nil : Array(ids).map(&:to_i).uniq
        @deals_only = ActiveModel::Type::Boolean.new.cast(deals_only)
        @locale = locale
        @rate = Ecommerce::Shopping::Amounts.exchange_rate
      end

      def call
        scope = Ecommerce::Product.active.in_stock.includes(:brand)
        scope = scope.where.not(id: @exclude_ids) if @exclude_ids.any?
        scope = filter_category(scope) if @category.present? && @ids.nil?

        candidates =
          if @ids
            scope.where(id: @ids).sort_by { |product| @ids.index(product.id) }
          elsif @query.present?
            Globalize.with_locale(@locale) { scope.search_by_name(@query).limit(60).to_a }
          elsif @deals_only
            promo_ids = Ecommerce::ComboDiscount.active.pluck(:product_id_1)
            scope.where("show_callout = TRUE OR (discounted_price_cents > 0 AND discounted_price_cents < price_cents) OR ecommerce_products.id IN (?)", promo_ids.presence || [0])
                 .order(Arel.sql("home_featured DESC, product_order ASC NULLS LAST")).limit(60).to_a
          else
            scope.order(Arel.sql("home_featured DESC, product_order ASC NULLS LAST")).limit(60).to_a
          end

        candidates = candidates.uniq(&:id).select { |p| within_price?(p) }
        candidates = candidates.select { |p| promo?(p) } if @deals_only
        presenter = ProductPresenter.new(user: @user, locale: @locale, rate: @rate)
        # Chosen products keep the order they came in.
        return candidates.first(@limit).map { |product| presenter.card(product) } if @ids
        brand_ids = purchased_brand_ids

        # Search relevance first, in bands of 4 so a promo can lift a product
        # past a near-equal match; then promo, margin and brand history.
        ranked = candidates.each_with_index.sort_by do |product, index|
          [
            index / 4,
            promo?(product) ? 0 : 1,
            -margin(product),
            brand_ids.include?(product.brand_id) ? 0 : 1
          ]
        end.map(&:first)

        ranked.first(@limit).map { |product| presenter.card(product) }
      end

      private

      def filter_category(scope)
        names = Ecommerce::Category::Translation.where("name ILIKE ?", "%#{ActiveRecord::Base.sanitize_sql_like(@category)}%").pluck(:ecommerce_category_id)
        tags = Ecommerce::Category::Translation.where(ecommerce_category_id: names, locale: Ecommerce.backoffice_default_locale).pluck(:name)
        return scope if tags.empty?
        Globalize.with_locale(Ecommerce.backoffice_default_locale) { scope.tagged_with(tags, any: true, on: :categories) }
      end

      def within_price?(product)
        pen = product.current_price(@user).to_f * @rate
        return false if @min_pen && pen < @min_pen
        return false if @max_pen && pen > @max_pen
        true
      end

      def promo?(product)
        product.promoted? ||
          Ecommerce::ComboDiscount.active.where(product_id_1: product.id).exists?
      end

      def margin(product)
        price = product.current_price(@user).to_f
        return 0 if price <= 0 || product.costo_cents.to_i <= 0
        (price - product.costo_cents.to_f / 100) / price
      end

      def purchased_brand_ids
        return [] unless @user
        Ecommerce::Product.joins("INNER JOIN ecommerce_order_items oi ON oi.product_id = ecommerce_products.id")
          .joins("INNER JOIN ecommerce_orders o ON o.id = oi.order_id")
          .where("o.user_id = ? AND o.payment_status = ?", @user.id, Ecommerce::Order.payment_statuses[:paid])
          .distinct.pluck(:brand_id)
      end
    end
  end
end
