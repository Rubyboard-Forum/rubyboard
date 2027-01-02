require "tempfile"

module BoardMove
  # Only for stopped clones. Each checkpoint and its ID mappings commit
  # together. The normal rehearsal and small import remain fully atomic.
  class StagedImport < Import
    def resume!(apply:, batch_size: 1_000)
      raise Invalid, "Review the move before staging" unless apply.present? && batch_size.positive?
      package.each do |row|
        package.bytes(row) if Package::MEDIA.include?(row["type"])
        review_retention(row)
      end
      @retention_reviewed = true
      raise Invalid, "Changed package or destination" unless apply == approval

      ApplicationRecord.uncached do
        Tempfile.create("discussions", binmode: true) do |copy|
          File.open(package.discussions, "rb") { |file| IO.copy_stream(file, copy) }
          copy.flush
          @reader = BoardTransfer::Reader.new(copy.path)
          reader.each { |_| }
          raise Invalid, "Changed discussion file" unless reader.digest == package.discussion_digest
          open_checkpoint
          batch = []
          index = 0
          reader.each do |row|
            index += 1
            next if index <= @checkpoint.processed
            batch << row
            next if batch.size < batch_size || row["type"] == "topic"
            commit_batch(batch, index)
            yield index if block_given?
            batch.clear
          end
          MoveCheckpoint.transaction do
            lock_checkpoint!
            batch.each { |row| import_row(row) }
            finish_topic
            # Release the category FK before the placeholder can be removed.
            @checkpoint.destroy!
            finish_import
            verify_holds!
          end
        end
      end
      reader.counts
    end

    private

    def open_checkpoint
      MoveCheckpoint.transaction do
        @checkpoint = MoveCheckpoint.lock.find_by(source: @source)
        if @checkpoint
          raise Invalid, "Another version is already staged" unless @checkpoint.approval == approval
          @category = @checkpoint.category
          @forum, @topic = @checkpoint.forum, @checkpoint.topic
          @renamed = @checkpoint.renamed
          refs = ImportReference.where(source: @source)
          @authors = refs.where(kind: "author").pluck(:original_id, :local_id).to_h
          package.each do |row|
            case row["type"]
            when *AccessRecord::KINDS then @access.add(row)
            when "section"
              key = row.fetch("id")
              @sections[key] = Category.find(refs.find_by!(kind: "category", original_id: key).local_id)
            when "branch" then @branches[row.fetch("id")] = row
            when "issue" then @issues << row.slice("kind", "id", "reason")
            end
          end
        else
          raise Invalid, "Already imported" if ImportReference.exists?(source: @source) || LegacyAlias.exists?(source: @source)
          @category = Category.create!(name: "Imported · #{@source}")
          prepare_import
          @checkpoint = MoveCheckpoint.create!(source: @source, approval: approval, category: @category, renamed: renamed)
        end
      end
    end

    def lock_checkpoint!
      expected = @checkpoint.processed
      @checkpoint.lock!
      raise Invalid, "Another process advanced this import" unless @checkpoint.processed == expected
    end

    def commit_batch(rows, index)
      MoveCheckpoint.transaction do
        lock_checkpoint!
        rows.each { |row| import_row(row) }
        @topic&.update_column(:updated_at, @topic.updated_at)
        @checkpoint.update!(processed: index, renamed: renamed, topic: @topic, forum: @forum)
      end
    end
  end
end
