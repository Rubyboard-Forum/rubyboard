class PostRevision < ApplicationRecord
  validates :markup, inclusion: { in: PostMarkup::FORMATS.keys }
  belongs_to :post
  belongs_to :editor, class_name: "Member", optional: true
  encrypts :body
end
