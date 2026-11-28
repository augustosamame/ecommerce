class AddSortOrderToProductPrices < ActiveRecord::Migration[7.0]
  # Display order of a product within its pricelist (lowest first). Used when
  # a comprobante autopopulates a client's pricelist; ties fall back to name.
  def change
    add_column :ecommerce_product_prices, :sort_order, :integer, default: 0, null: false
  end
end
