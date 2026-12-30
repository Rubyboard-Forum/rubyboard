class ImportedHelpRecord < ApplicationRecord
  include ImportedCatalogRecord

  def self.catalog_name = "help"
  def self.record_validator = BoardMove::HelpRecord

  def language_pack?
    fields.is_a?(Hash) && fields["usetranslation"] != 0
  end

  def transfer_row
    super.merge("language_pack" => language_pack?)
  end
end
