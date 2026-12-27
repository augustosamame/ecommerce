module Ecommerce
  class Product < ApplicationRecord
    include Ecommerce::SessionInfo

    #define_attribute_methods :total_quantity

    translates :name, :short_description, :description
    globalize_accessors :locales => [:"en-PE", :"es-PE"], :attributes => [:name, :short_description, :description]

    belongs_to :category, optional: true
    belongs_to :brand
    belongs_to :supplier
    belongs_to :accounting_code_family, optional: true
    belongs_to :discount_group, class_name: "Ecommerce::DiscountGroup", optional: true
    #belongs_to :coupon, optional: true
    has_and_belongs_to_many :coupons, join_table: :coupons_products

    has_many :product_properties
    has_many :properties, through: :product_properties
    has_many :product_skus, inverse_of: :product
    has_many :product_taxes, inverse_of: :product, dependent: :destroy
    has_many :active_variants, -> { where(deleted_at: nil) }, class_name: 'ProductSku'
    has_many :product_prices

    has_many :cross_sell_products, :class_name => "Ecommerce::Product", :foreign_key => "cross_parent_id"
    has_many :combo_components, dependent: :destroy
    has_many :component_products, through: :combo_components

    has_many :media, class_name: 'Ecommerce::ProductMedia', dependent: :destroy, inverse_of: :product

    #after_commit :create_product_taxes, on: :create

    attr_accessor :tax_1_check, :tax_2_check, :tax_3_check, :tax_1_amount, :tax_2_amount, :tax_3_amount
    attr_accessor :temp_product_price, :search

    extend FriendlyId
    friendly_id :permalink_candidates, use: :slugged, slug_column: :permalink

    include PgSearch::Model
    # Catalog search used by the website, the store page, the app API and the
    # WhatsApp bot. Matches each meaningful word of the query (filler words
    # like "de", "para", "the" are dropped) at the start of a word in the
    # product's Spanish or English name, ignoring accents. Products matching
    # every word come first; if none does and the query has 3+ words,
    # products matching at least half of them are returned, best match first.
    # One- and two-word queries need every word ("pasta integral" must not
    # return toothpaste).
    # (The old pg_search scope accepted any single word, so "chocolate belga
    # de leche" returned detergents through "de".)
    SEARCH_STOPWORDS = %w[
      de del la las el los lo y e o u a al en un una unos unas con para por que
      the of for and or with an in on to some any my me i you do have
      quiero busco necesito tienen tienes hay algo please
    ].to_set.freeze

    # On offer by itself: a callout or a lower price (combos are apart).
    def promoted?
      show_callout || (discounted_price.to_f > 0 && discounted_price.to_f < price.to_f)
    end

    def self.fold_text(text) = text.to_s.downcase.tr("áàäâéèëêíìïîóòöôúùüûñç", "aaaaeeeeiiiiooooouuuunc")
    private_class_method :fold_text

    def self.search_terms(query)
      fold_text(query).scan(/[[:alnum:]]+/)
        .reject { |w| SEARCH_STOPWORDS.include?(w) || (w.length < 2 && w !~ /\d/) }
        .map { |w| w.length > 4 ? w.sub(/e?s\z/, "") : w } # plurals: "vinos" finds "vino"
        .uniq.first(6)
    end

    # partial: true is for search boxes, where the customer may stop typing
    # mid-word: short words match as a prefix too ("yog" finds "Yogurt"), with
    # whole-word matches first. The bot sends full words, so for it "sal" is
    # salt and not salsa or salmon.
    def self.search_by_name(query, partial: false)
      terms = search_terms(query)
      # "que" on the way to "queso": a lone filler word is a partial word here.
      terms = fold_text(query).scan(/[[:alnum:]]{2,}/) if partial && terms.empty? && query.to_s.split.size == 1
      return none if terms.empty?

      patterns = terms.map { |w| partial || w.length > 3 ? "\\m#{w}" : "\\m#{w}\\M" }
      all_words = name_match(terms, patterns, terms.size)
      return all_words if all_words.exists?

      # Nothing under the words as written: "bolsitas" also means "bolsas".
      wider = terms.zip(patterns).map { |w, pattern| [pattern, diminutive_pattern(w)].compact.join("|") }
      if wider != patterns
        patterns = wider
        all_words = name_match(terms, patterns, terms.size)
      end
      return all_words if terms.size <= 2 || all_words.exists?
      name_match(terms, patterns, (terms.size / 2.0).ceil)
    end

    # The base word of a Spanish diminutive, as a whole word: bolsita → bolsa,
    # panecito → pan, frasquito → frasco. Nil for any other word.
    def self.diminutive_pattern(word)
      stems = [word[/\A(.{3,})it[oa]s?\z/, 1], word[/\A(.{3,}?)e?cit[oa]s?\z/, 1]].compact
      return if stems.empty?
      stems = stems.flat_map { |stem| [stem, (stem.sub(/qu\z/, "c") if stem.end_with?("qu"))] }.compact.uniq
      "\\m(#{stems.join('|')})[aoe]?s?\\M"
    end
    private_class_method :diminutive_pattern

    def self.name_match(terms, patterns, needed)
      conn = connection
      folded = "translate(lower(t.name), 'áàäâéèëêíìïîóòöôúùüûñç', 'aaaaeeeeiiiiooooouuuunc')"
      count = ->(list) { list.map { |pattern| "(bool_or(#{folded} ~ #{conn.quote(pattern)}))::int" }.join(" + ") }
      score = count.(patterns)
      # Short words found whole ("sal") go before names that only start with them ("salsa").
      short = terms.select { |w| w.length <= 3 }.map { |w| "\\m#{w}\\M" }
      whole = short.any? ? count.(short) : "0"
      matches = "SELECT t.ecommerce_product_id AS product_id, #{score} AS score, #{whole} AS whole_words, MIN(length(t.name)) AS name_length " \
                "FROM ecommerce_product_translations t GROUP BY t.ecommerce_product_id HAVING #{score} >= #{needed.to_i}"
      joins("INNER JOIN (#{matches}) name_matches ON name_matches.product_id = ecommerce_products.id")
        .order(Arel.sql("name_matches.score DESC, name_matches.whole_words DESC, name_matches.name_length ASC"))
    end
    private_class_method :name_match

    scope :in_stock, -> { where("stockable = ? or total_quantity != ?", false, 0) }
    scope :active, -> { where(status: "active") }
    scope :active_not_banana, -> { where(status: "active").tagged_with("Alcoholic Drinks", :exclude => true) }

    paginates_per 9

    enum status: {active: 0, inactive: 1}

    acts_as_taggable_on :categories

    accepts_nested_attributes_for :product_skus, reject_if: proc { |attributes| attributes['sku'].blank? }, :allow_destroy => true
    accepts_nested_attributes_for :product_properties, reject_if: proc { |attributes| attributes['description'].blank? }, allow_destroy: true
    accepts_nested_attributes_for :combo_components, reject_if: proc { |attributes| attributes['component_product_id'].blank? }, allow_destroy: true
    accepts_nested_attributes_for :media,
                                  reject_if: ->(attrs) { attrs['file'].blank? && attrs['id'].blank? },
                                  allow_destroy: true

    mount_uploader :image, Ecommerce::ProductImageUploader

    monetize :price_cents
    monetize :discounted_price_cents
    monetize :usd_price_cents
    monetize :usd_discounted_price_cents
    monetize :costo_cents

    #validates :category_id, presence: true
    validates_presence_of :category_list
    validates :name, presence: true, length: { maximum: 165 }
    validate :no_duplicate_combo_components
    validate :expiration_date_format

    after_save :notify_stock_alert_users
    after_save :reset_component_combo_if_no_components

    def notify_stock_alert_users
      if self.saved_change_to_total_quantity?
        if self.saved_changes[:total_quantity][0]
          if self.saved_changes[:total_quantity][0] <= 0 && self.saved_changes[:total_quantity][1] > 0
            send_notifications_stock_alert_users
          end
        end
      end
    end

    def send_notifications_stock_alert_users
      Ecommerce::StockAlert.where(product_id: self.id, status: 'active').each do |stock_alert|
        #TwilioIntegration.new.send_sms_to_user("The product #{self.name} is back in stock at Expatshop.pe. https://expatshop.pe/store/products/#{self.id}", stock_alert.user_id)
        SendBackInStockWorker.perform_async(self.name, self.id, stock_alert.user_id)
        SendExpoPushWorker.perform_async(
          stock_alert.user_id,
          "¡Volvió a stock!",
          "#{self.name} ya está disponible. ¡Apúrate antes que se agote!",
          { type: "back_in_stock", product_id: self.id }
        )
        stock_alert.destroy
      end
    end

    def permalink_candidates
      [
        :name,
        [:name, :id]
      ]
    end

    def in_stock?

      return !self.total_quantity || self.total_quantity > 0
    end

    def discounted?
      self.discounted_price_cents < self.price_cents
    end

    # Locale-independent picker label: "Nombre ES · English Name (permalink)".
    # Admin dropdowns filter client-side against the visible text, so labels
    # built from the session-locale name (or the permalink alone) made the
    # other language unsearchable.
    def bilingual_label
      tr = translations.index_by { |t| t.locale.to_s }
      es = tr.keys.grep(/\Aes/).map { |k| tr[k].name }.find(&:present?)
      en = tr.keys.grep(/\Aen/).map { |k| tr[k].name }.find(&:present?)
      parts = [es.presence || en.presence || permalink]
      parts << en if en.present? && en != parts.first
      "#{parts.join(' · ')} (#{permalink})"
    end

    def pricelist_price_cents(pricelist)
      return ProductPrice.find_by(product_id: self.id, pricelist_id: pricelist.id).try(:price_cents)
    end

    def pricelist_discounted_price_cents(pricelist)
      return ProductPrice.find_by(product_id: self.id, pricelist_id: pricelist.id).try(:discounted_price_cents)
    end

    def pricelist_price(pricelist)
      return ProductPrice.find_by(product_id: self.id, pricelist_id: pricelist.id).try(:price)
    end

    def pricelist_discounted_price(pricelist)
      return ProductPrice.find_by(product_id: self.id, pricelist_id: pricelist.id).try(:discounted_price)
    end

    def current_price(current_user)
      if current_user.try(:pricelist_id).blank? || Ecommerce::ProductPrice.find_by(product_id: self.id, pricelist_id: current_user.pricelist_id).blank?
        case Ecommerce::SessionInfo.current_session_currency
        when "usd"
          return [self.price, self.discounted_price].min  #all prices in dollars
        when "pen"
          return [self.price, self.discounted_price].min
        else
          return [self.price, self.discounted_price].min
        end
      else
        new_price = Ecommerce::ProductPrice.find_by(product_id: self.id, pricelist_id: current_user.pricelist_id).price
        new_discounted_price = Ecommerce::ProductPrice.find_by(product_id: self.id, pricelist_id: current_user.pricelist_id).discounted_price
        case Ecommerce::SessionInfo.current_session_currency
        when "usd"
          return [new_price, new_discounted_price].min  #all prices in dollars
        when "pen"
          return [new_price, new_discounted_price].min
        else
          return [new_price, new_discounted_price].min
        end
      end
    end

    def current_price_cents
      case Ecommerce::SessionInfo.current_session_currency
      when "usd"
        [self.price_cents, self.discounted_price_cents].min #all prices in dollars
      when "pen"
        [self.price_cents, self.discounted_price_cents].min
      else
        [self.price_cents, self.discounted_price_cents].min
      end
    end

    def create_product_taxes
      default_taxes = Ecommerce::Control.find_by!(name: "default_taxes").text_value.split(",")
      default_taxes.each_cons(2) { |tax, amount|
        found_tax = Ecommerce::Tax.find_by!(tax_name: tax)
        Ecommerce::ProductTax.create(tax_id: found_tax.id , product_id: self.id, tax_amount: amount.to_f)
      }
    end

    def translated_category_list
      tcl = Array.new
      self.category_list.each do |cl|
        category_id = Ecommerce::Category::Translation.find_by(locale: Ecommerce.backoffice_default_locale, name: cl).try(:ecommerce_category_id)
        translated_category = Ecommerce::Category::Translation.find_by(locale: I18n.locale, ecommerce_category_id: category_id).try(:name)
        tcl << (translated_category || cl)
      end
      return tcl

    end


    # Backoffice enters the expiration date as dd/mm/yyyy. Parsed explicitly
    # day-first (never month-first); an unparseable value is kept raw so the
    # validation below can reject it instead of silently saving blank.
    def expiration_date=(value)
      if value.is_a?(String) && (m = value.strip.match(%r{\A(\d{1,2})/(\d{1,2})/(\d{4})\z}))
        @invalid_expiration_date = nil
        date = Date.new(m[3].to_i, m[2].to_i, m[1].to_i) rescue nil
        @invalid_expiration_date = value.strip if date.nil?
        super(date)
      else
        @invalid_expiration_date = nil
        super(value)
        @invalid_expiration_date = value.strip if value.is_a?(String) && value.strip.present? && expiration_date.nil?
      end
    end

    # Value for the dd/mm/yyyy form field (keeps a rejected entry on re-render).
    def expiration_date_input
      @invalid_expiration_date || expiration_date&.strftime("%d/%m/%Y")
    end

    def expiration_date_format
      return unless @invalid_expiration_date
      errors.add(:expiration_date, "no es una fecha válida (use dd/mm/aaaa): #{@invalid_expiration_date}")
    end

    private

    def reset_component_combo_if_no_components
      if component_combo && combo_components.reload.empty?
        update_column(:component_combo, false)
      end
    end

    def no_duplicate_combo_components
      component_ids = combo_components.reject(&:marked_for_destruction?).map(&:component_product_id)
      if component_ids.length != component_ids.uniq.length
        errors.add(:base, "No se puede agregar el mismo producto como componente más de una vez")
      end
    end

  end
end
