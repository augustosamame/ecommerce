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

      def initialize(query: nil, category: nil, min_pen: nil, max_pen: nil, limit: 6, user: nil, exclude_ids: [], deals_only: false, locale: I18n.locale)
        @query = query.to_s.strip
        @category = category.to_s.strip
        @min_pen = min_pen.presence&.to_f
        @max_pen = max_pen.presence&.to_f
        @limit = limit.to_i.clamp(1, MAX_LIMIT)
        @user = user
        @exclude_ids = Array(exclude_ids).map(&:to_i)
        @deals_only = ActiveModel::Type::Boolean.new.cast(deals_only)
        @locale = locale
        @rate = Ecommerce::Shopping::Amounts.exchange_rate
      end

      def call
        scope = Ecommerce::Product.active.in_stock.includes(:brand)
        scope = scope.where.not(id: @exclude_ids) if @exclude_ids.any?
        scope = filter_category(scope) if @category.present?

        candidates =
          if @query.present?
            Globalize.with_locale(@locale) { scope.search_by_name(@query).limit(60).to_a }
          elsif @deals_only
            promo_ids = Ecommerce::ComboDiscount.active.pluck(:product_id_1)
            scope.where("show_callout = TRUE OR (discounted_price_cents > 0 AND discounted_price_cents < price_cents) OR ecommerce_products.id IN (?)", promo_ids.presence || [0])
                 .order(Arel.sql("home_featured DESC, product_order ASC NULLS LAST")).limit(60).to_a
          else
            scope.order(Arel.sql("home_featured DESC, product_order ASC NULLS LAST")).limit(60).to_a
          end
        candidates = fallback_by_words(scope) if candidates.empty? && @query.present?

        candidates = candidates.uniq(&:id).select { |p| within_price?(p) }
        candidates = candidates.select { |p| promo?(p) } if @deals_only
        presenter = ProductPresenter.new(user: @user, locale: @locale, rate: @rate)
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

      # pg_search with every word required finds nothing for "red wine for
      # dinner"; retry word by word and keep products that match any word.
      def fallback_by_words(scope)
        words = @query.split(/\s+/).select { |w| w.length >= 3 }.first(5)
        Globalize.with_locale(@locale) do
          words.flat_map { |w| scope.search_by_name(w).limit(20).to_a }
        end
      end

      def within_price?(product)
        pen = product.current_price(@user).to_f * @rate
        return false if @min_pen && pen < @min_pen
        return false if @max_pen && pen > @max_pen
        true
      end

      def promo?(product)
        product.show_callout || product.discounted_price.to_f < product.price.to_f && product.discounted_price.to_f > 0 ||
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
