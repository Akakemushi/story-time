class AddVisualContinuityFields < ActiveRecord::Migration[7.1]
  def change
    # The genre picked on the new-story form; decides the story's art style.
    add_column :stories, :genre, :string
    # Snapshot of the story's visual continuity notes (art style, characters,
    # items, locations) as of this segment. Stored per segment, not per story,
    # because the two pre-generated branches must not share notes.
    add_column :story_segments, :visual_notes, :jsonb
  end
end
