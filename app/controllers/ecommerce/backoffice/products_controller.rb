require_dependency "ecommerce/application_controller"

module Ecommerce
  class Backoffice::ProductsController < Backoffice::BaseController
    before_action :set_backoffice_product, only: [:show, :edit, :update, :best_in_place_update, :best_in_place_translation_update, :destroy]
    authorize_resource :class => "Ecommerce::Product" #we have to do this because controller and model do not have the same namespace

    # GET /backoffice/products
    def index
      @backoffice_products = Product.all.order(:product_order, id: :desc)
    end

    # GET /backoffice/products/autocomplete?term=...&with_categories=1
    # Returns up to 20 products matching the term against either the legacy
    # `ecommerce_products.name` column or any Globalize translation row in
    # `ecommerce_product_translations.name`. LEFT OUTER joins the translations
    # so products without a translation row still match. When `with_categories=1`
    # the label is decorated with the product's category list (used by the dual
    # "products and categories" search field). Replaces the layout before_action
    # that previously loaded every product into memory.
    def autocomplete
      authorize! :read, Ecommerce::Product
      term = params[:term].to_s.strip
      if term.blank?
        return render(json: [])
      end

      pattern = "%#{ActiveRecord::Base.sanitize_sql_like(term)}%"
      scope = Ecommerce::Product
                .left_joins(:translations)
                .where(
                  'ecommerce_products.name ILIKE :p OR ecommerce_product_translations.name ILIKE :p',
                  p: pattern
                )
                .order('ecommerce_products.id DESC')
                .limit(20)
                .distinct

      with_categories = ActiveModel::Type::Boolean.new.cast(params[:with_categories])
      scope = scope.includes(:translations)
      scope = scope.includes(:taggings) if with_categories

      results = scope.map do |product|
        # The backoffice runs in en-PE; a product created only in Spanish has
        # no name in that locale and came back as null. Fall back to any.
        name = product.name.presence || product.translations.map(&:name).find(&:present?)
        label = name
        if with_categories
          cats = product.category_list.to_a
          label = "#{label} - #{cats.join(',')}" if cats.any?
        end
        { id: product.id, label: label, value: name }
      end
      render json: results
    end

    def cross_selling
      children = Ecommerce::Product.where(cross_sell_default: true).pluck(:id).uniq
      children += Ecommerce::Product.where("cross_parent_id IS NOT NULL").pluck(:cross_parent_id).uniq
      @backoffice_products = Ecommerce::Product.where(id: children).order(:product_order, id: :desc)
    end

    # GET /backoffice/products/1
    def show
      @product_prices = ProductPrice.where(product_id: @backoffice_product.id)
    end

    # GET /backoffice/products/new
    def new
      @backoffice_product = Product.new
      @normalized_category_list = []
      @backoffice_product.stockable = true
      @tax1 = Ecommerce::Tax.first.try(:tax_name)
      @tax2 = Ecommerce::Tax.second.try(:tax_name)
      @tax3 = Ecommerce::Tax.third.try(:tax_name)
      default_taxes = Ecommerce::Control.find_by!(name: "default_taxes").text_value.split(",")
      counter = 1
      default_taxes.each_cons(2) { |tax, amount|
        eval("@backoffice_product.tax_#{counter}_check = true")
        eval("@backoffice_product.tax_#{counter}_amount = amount.to_f")
        counter +=1
      }
      @cross_sell_products = Ecommerce::Product.active
      @all_products = Ecommerce::Product.active.includes(:translations).order(:id)

      #@backoffice_product.product_skus.build
    end

    # GET /backoffice/products/1/edit
    def edit
      @normalized_category_list = normalize_category_list_for_locale(@backoffice_product.category_list)
      #@backoffice_product.tax_1_check = @backoffice_product.product_taxes.try(:first).try(:tax).try(:name)
      @tax1 = Ecommerce::Tax.first.try(:tax_name)
      @tax2 = Ecommerce::Tax.second.try(:tax_name)
      @tax3 = Ecommerce::Tax.third.try(:tax_name)
      #counter = 1
      found_igv = @backoffice_product.product_taxes.find_by(tax_id: Ecommerce::Tax.first.try(:id))
      @backoffice_product.tax_1_check = true if found_igv
      @backoffice_product.tax_1_amount = found_igv.try(:tax_amount) if @backoffice_product.tax_1_check
      found_isc = @backoffice_product.product_taxes.find_by(tax_id: Ecommerce::Tax.second.try(:id))
      @backoffice_product.tax_2_check = true if found_isc
      @backoffice_product.tax_2_amount = found_isc.try(:tax_amount) if @backoffice_product.tax_2_check
      found_other = @backoffice_product.product_taxes.find_by(tax_id: Ecommerce::Tax.third.try(:id))
      @backoffice_product.tax_3_check = true if found_other
      @backoffice_product.tax_3_amount = found_other.try(:tax_amount) if @backoffice_product.tax_3_check
      @cross_sell_products = Ecommerce::Product.active
      @all_products = Ecommerce::Product.active.includes(:translations).order(:id)

      #@backoffice_product.product_taxes.each do |pt|
      #  eval("@backoffice_product.tax_#{counter}_check = true")
      #  eval("@backoffice_product.tax_#{counter}_amount = pt.tax_amount")
      #  counter +=1
      #end
    end

    # POST /backoffice/products
    def create
      @backoffice_product = Product.new(backoffice_product_params)
      @backoffice_product.usd_price_cents = @backoffice_product.price_cents
      @backoffice_product.usd_discounted_price_cents = @backoffice_product.discounted_price_cents
      @backoffice_product.category_list.add(backoffice_product_params[:category_id])
      #@backoffice_product.permalink = @backoffice_product.name
      if @backoffice_product.save
        set_taxes_from_params
        redirect_to backoffice_product_path(@backoffice_product), notice: 'Product was successfully created.'
      else
        Rails.logger.error @backoffice_product.errors
        @all_products = Ecommerce::Product.active.joins(:translations).order('ecommerce_product_translations.name')
        @cross_sell_products = Ecommerce::Product.active
        render :new
      end
    end

    # PATCH/PUT /backoffice/products/1
    def update
      if @backoffice_product.update(backoffice_product_params)
        set_taxes_from_params
        @backoffice_product.category_list = backoffice_product_params[:category_id]
        @backoffice_product.usd_price_cents = @backoffice_product.price_cents
        @backoffice_product.usd_discounted_price_cents = @backoffice_product.discounted_price_cents
        @backoffice_product.save
        redirect_to backoffice_product_path(@backoffice_product), notice: 'Product was successfully updated.'
      else
        @all_products = Ecommerce::Product.active.joins(:translations).order('ecommerce_product_translations.name')
        @cross_sell_products = Ecommerce::Product.active
        render :edit
      end
    end

    def best_in_place_update
      if @backoffice_product.update(backoffice_product_params)
        head :ok
      else
        Rails.logger.error "Unable to update product order in place. Error: #{@backoffice_product.errors.inspect}"
        head :ok
      end
    end

    def best_in_place_translation_update
      if @backoffice_product.update(backoffice_product_params)
        head :ok
      else
        Rails.logger.error "Unable to update product order in place. Error: #{@backoffice_product.errors.inspect}"
        head :ok
      end
    end

    def set_taxes_from_params
      if backoffice_product_params[:tax_1_check] == "0" || backoffice_product_params[:tax_1_check].blank?
        found_tax = Ecommerce::Tax.first
        found_product_tax = Ecommerce::ProductTax.find_by(tax_id: found_tax.try(:id), product_id: @backoffice_product.id)
        found_product_tax.destroy if found_product_tax
      else
        found_tax = Ecommerce::Tax.first
        found_product_tax = Ecommerce::ProductTax.find_by(tax_id: found_tax.try(:id), product_id: @backoffice_product.id)
        if found_product_tax
          found_product_tax.update(tax_amount: backoffice_product_params[:tax_1_amount])
        else
          Ecommerce::ProductTax.create(tax_id: found_tax.id, product_id: @backoffice_product.id, tax_amount: backoffice_product_params[:tax_1_amount])
        end
      end
      if backoffice_product_params[:tax_2_check] == "0" || backoffice_product_params[:tax_2_check].blank?
        found_tax = Ecommerce::Tax.second
        found_product_tax = Ecommerce::ProductTax.find_by(tax_id: found_tax.try(:id), product_id: @backoffice_product.id)
        found_product_tax.destroy if found_product_tax
      else
        found_tax = Ecommerce::Tax.second
        found_product_tax = Ecommerce::ProductTax.find_by(tax_id: found_tax.try(:id), product_id: @backoffice_product.id)
        if found_product_tax
          found_product_tax.update(tax_amount: backoffice_product_params[:tax_2_amount])
        else
          Ecommerce::ProductTax.create(tax_id: found_tax.id , product_id: @backoffice_product.id, tax_amount: backoffice_product_params[:tax_2_amount])
        end
      end
      if backoffice_product_params[:tax_3_check] == "0" || backoffice_product_params[:tax_3_check].blank?
        found_tax = Ecommerce::Tax.third
        found_product_tax = Ecommerce::ProductTax.find_by(tax_id: found_tax.try(:id), product_id: @backoffice_product.id)
        found_product_tax.destroy if found_product_tax
      else
        found_tax = Ecommerce::Tax.third
        found_product_tax = Ecommerce::ProductTax.find_by(tax_id: found_tax.try(:id), product_id: @backoffice_product.id)
        if found_product_tax
          found_product_tax.update(tax_amount: backoffice_product_params[:tax_3_amount])
        else
          Ecommerce::ProductTax.create(tax_id: found_tax.id, product_id: @backoffice_product.id, tax_amount: backoffice_product_params[:tax_3_amount])
        end
      end
    end

    # DELETE /backoffice/products/1
    def destroy
      @backoffice_product.destroy
      redirect_to backoffice_products_url, notice: 'Product was successfully destroyed.'
    end

    private
      # Use callbacks to share common setup or constraints between actions.
      def set_backoffice_product
        @backoffice_product = Product.friendly.find(params[:id])
      end

      # Only allow a trusted parameter "white list" through.
      def backoffice_product_params
        params.require(:product).permit(:weight, :expiration_date, :country, :tipo_producto, :coupon, :coupons, :coupon_id, :tax_1_check, :tax_1_amount, :tax_2_check, :tax_2_amount, :tax_3_check, :tax_3_amount, :status, :brand_id, :supplier_id, :accounting_code_family_id, :name, :short_description, :description, :description2, :price_cents, :discounted_price_cents, :discount_group_id, :costo_cents, :total_quantity, :stockable, :days_to_restock, :home_featured, :product_order, :image, :image_cache, Product.globalize_attribute_names, :show_callout, :callout_label_en, :collout_label_es, :callout_discount, :callout_discount_label_en, :callout_discount_label_es, :cross_sell_default, :component_combo, cross_sell_product_ids: [], cross_parent_ids: [], category_id: [], category_list: [], coupon_ids: [], :product_skus_attributes => [:id, :sku, :price_cents, :status, :_destroy], :combo_components_attributes => [:id, :component_product_id, :quantity, :_destroy], :media_attributes => [:id, :file, :media_type, :position, :_destroy])
      end

      # Map each saved category tag to the Category's name in the current
      # admin locale. The dropdown options on the form are
      # `Ecommerce::Category` records rendered with `category.name`, which is
      # Globalize-translated. `category_list` (acts_as_taggable_on) returns the
      # raw tag string from whatever locale was active at save time, so a tag
      # saved as "Wines" doesn't match the "Vinos" option under es-PE and gets
      # silently dropped by Select2.val(). Resolving each tag via any-locale
      # `Category::Translation` lookups, then re-translating into the current
      # locale, lets the matching option be found and pre-selected. Tags with
      # no matching Category record (e.g. tag-only values like "Offers &
      # Discounts") fall through unchanged and are appended as new options in
      # the form's JS.
      def normalize_category_list_for_locale(tag_names)
        names = tag_names.to_a
        return [] if names.empty?

        any_locale = Ecommerce::Category::Translation
                       .where(name: names)
                       .pluck(:name, :ecommerce_category_id)
                       .to_h
        current_locale = Ecommerce::Category::Translation
                           .where(ecommerce_category_id: any_locale.values, locale: I18n.locale)
                           .pluck(:ecommerce_category_id, :name)
                           .to_h

        names.map do |tag|
          cat_id = any_locale[tag]
          cat_id ? (current_locale[cat_id] || tag) : tag
        end
      end
  end
end
