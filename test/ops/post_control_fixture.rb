module PostControlFixture
  def self.rows(opener, first, guest, last)
    [
      { post: opener, counted: false, edit_locked: true, show_signature: true, reply_to: 0 },
      { post: first, counted: true, edit_locked: false, show_signature: false, reply_to: 0 },
      { post: guest, counted: true, edit_locked: false, show_signature: true, reply_to: first },
      { post: last, counted: false, edit_locked: false, show_signature: true, reply_to: guest }
    ]
  end

  def self.verify!(posts, controls)
    ids = posts.to_h { |row| [row.fetch("body"), row.fetch("id")] }
    guest = ids.keys.find { |body| body.start_with?("Guest post") }
    expected = rows(ids.fetch("Hi"), ids.fetch("Look at this"), ids.fetch(guest), ids.fetch(BoardTransfer::NO_TEXT))
    actual = controls.map { |row| row.except("type").transform_keys(&:to_sym) }
    raise "Post flags or reply links changed" unless actual.sort_by { |row| row[:post] } == expected.sort_by { |row| row[:post] }
  end
end
