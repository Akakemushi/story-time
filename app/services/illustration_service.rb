require "json"
require "base64"

# Illustrates one story segment while keeping characters, key items, places
# and art style consistent from picture to picture.
#
# Each segment carries a snapshot of "visual notes" (see StorySegment#visual_notes):
#
#   {
#     "art_style"  => "Epic high-fantasy oil painting, ...",   # fixed per story, from genre
#     "characters" => [{ "name", "age", "gender", "build", "skin", "hair", "eyes",
#                        "clothing", "accessories", "other_features" }],
#     "items"      => [{ "name", "description" }],
#     "locations"  => [{ "name", "description" }]
#   }
#
# Pipeline for a new segment, starting from the PARENT segment's notes:
#   1. One text call: report what the new passage adds to or changes in the
#      notes, and write the image prompt using the notes.
#   2. Generate the image.
#   3. Vision call: look at the image and report details the notes don't have
#      yet (things the image model invented, like the exact clothing).
#
# The model only ever returns *changes*; merging happens here in Ruby, so it
# can't drop or reword existing notes. Step 3 is fill-only: it can never
# overwrite an established detail.
#
# Every step is non-fatal: on failure the segment gets whatever was produced
# (notes without image, or image without the vision pass).
class IllustrationService
  Result = Struct.new(:image_data, :visual_notes, keyword_init: true)

  NOTE_LISTS = %w[characters items locations].freeze
  PLACEHOLDER_VALUE = /\A\s*(unknown|unspecified|not specified|not visible|n\/a|none|null|-)?\s*\z/i

  # Keyed by the genre values on the new-story form.
  ART_STYLES = {
    "adventure"  => "Vibrant painterly adventure illustration, bold dynamic composition, warm natural light, rich detail, classic adventure book-cover feel",
    "fairy-tale" => "Soft storybook watercolor and ink illustration, gentle pastel palette, whimsical and warm, classic picture-book style",
    "romance"    => "Romantic painterly illustration, warm golden-hour lighting, soft focus, delicate brushwork, elegant and emotional",
    "sci-fi"     => "Cinematic science-fiction concept art, sleek technology, dramatic volumetric lighting, cool blues with neon accents, highly detailed digital painting",
    "horror"     => "Dark atmospheric horror illustration, muted desaturated palette, deep shadows and drifting fog, eerie and unsettling but not gory",
    "fantasy"    => "Epic high-fantasy oil painting, rich saturated colors, dramatic lighting, intricate detail, classic fantasy book-cover style",
    "mystery"    => "Moody noir-inspired mystery illustration, low-key lighting, long shadows, muted tones with selective warm highlights"
  }.freeze
  DEFAULT_ART_STYLE = "Detailed painterly storybook illustration, rich colors, atmospheric lighting".freeze

  def self.art_style_for(genre)
    ART_STYLES.fetch(genre.to_s, DEFAULT_ART_STYLE)
  end

  def initialize(scene_text:, visual_notes:, genre: nil)
    @scene_text = scene_text
    @notes = blank_notes.merge((visual_notes || {}).to_h.deep_stringify_keys)
    @notes["art_style"] = self.class.art_style_for(genre) if @notes["art_style"].blank?
  end

  def call
    notes, image_prompt = update_notes_and_write_prompt
    image_data = generate_image(image_prompt)
    notes = fill_notes_from_image(notes, image_data) if image_data
    Result.new(image_data: image_data, visual_notes: notes)
  end

  private

  attr_reader :scene_text, :notes

  def blank_notes
    { "art_style" => nil, "characters" => [], "items" => [], "locations" => [] }
  end

  def notes_json(source)
    JSON.pretty_generate(source.slice(*NOTE_LISTS))
  end

  # Shared by both prompts so the two calls agree on what belongs in the notes.
  WHAT_BELONGS_IN_NOTES = <<~RULES.freeze
    What belongs in the notes:
    - characters: lasting appearance only (age, gender, build, skin, hair, eyes, clothing, accessories). "other_features" is for lasting marks such as freckles, scars, a beard or glasses. Never record pose, position, action, expression, mood or where the character is.
    - items: only important objects likely to appear again (plot objects, magical items, weapons, vehicles, a character's belongings). Not ordinary scenery such as ropes, signs, furniture or doors.
    - locations: only places the story is likely to return to.
    - Values are short and concrete: colors, shapes, materials, lengths. Leave a field out rather than writing "unknown".
    - Unnamed characters get a short descriptive name (for example "old ferryman"). Always use the exact name already in the notes for existing entries.
  RULES

  # --- Step 1 -------------------------------------------------------------

  NOTES_AND_PROMPT_INSTRUCTIONS = <<~PROMPT.freeze
    You are the continuity supervisor for an illustrated story. You keep "visual notes" that record how the story's characters, important items and places look, so that every illustration shows them the same way.

    You will receive the current visual notes (JSON), the fixed art style, and the newest story passage. Reply with JSON of this exact shape:
    {
      "note_changes": {
        "characters": [{"name": "", "...changed or new fields only": ""}],
        "items": [{"name": "", "description": ""}],
        "locations": [{"name": "", "description": ""}]
      },
      "image_prompt": ""
    }

    Rules for "note_changes":
    - List ONLY what the passage adds or changes. Leave out everything that stays the same; empty lists are normal.
    - New characters, items or places: include every detail the passage states or clearly implies.
    - Existing entries: include the name plus only the fields the passage explicitly changes (for example a character changes clothes, cuts their hair, or is injured).
    - Character fields: name, age, gender, build, skin, hair, eyes, clothing, accessories, other_features.

    #{WHAT_BELONGS_IN_NOTES}
    Rules for "image_prompt" (for an AI image generator, under 150 words):
    - Show the single most visually interesting moment of the passage, preferring interactions between characters and/or objects, with the setting and mood in the background.
    - Describe every character and item in that moment using the notes' details exactly (age, gender, build, skin, hair, eyes, clothing, accessories), including any changes you just made. Do not change or leave out those details. Use descriptions, not just names; the image generator does not know who the characters are.
    - Where the notes lack a detail, describe it with concrete details that fit the passage. Never write "unspecified", "unknown" or similar.
    - Do not include characters or items that are not in that moment.
    - Include the art style exactly as given.
    - End with: "No text, letters or captions in the image."
  PROMPT

  def update_notes_and_write_prompt
    reply = OpenaiService.chat(
      [
        { role: "system", content: NOTES_AND_PROMPT_INSTRUCTIONS },
        { role: "user", content: <<~MSG }
          Art style: #{notes['art_style']}

          Current visual notes:
          #{notes_json(notes)}

          Newest passage:
          #{scene_text}
        MSG
      ],
      json: true
    )
    updated = merge_changes(notes, sanitize_lists(reply["note_changes"]), overwrite: true)
    prompt = reply["image_prompt"].presence || fallback_image_prompt
    [updated, prompt]
  rescue OpenaiService::ApiError, Faraday::Error, JSON::ParserError => e
    log "Continuity notes update failed (non-fatal, keeping previous notes): #{e.message}"
    [notes, fallback_image_prompt]
  end

  def fallback_image_prompt
    "#{notes['art_style']}. An illustration of this scene: #{scene_text.truncate(800)} No text, letters or captions in the image."
  end

  # --- Step 2 -------------------------------------------------------------

  def generate_image(prompt)
    log "Image prompt: #{prompt}"
    OpenaiService.generate_image(prompt)
  rescue OpenaiService::ApiError, Faraday::Error => e
    log "Image generation failed (non-fatal): #{e.message}"
    nil
  end

  # --- Step 3 -------------------------------------------------------------

  IMAGE_REVIEW_INSTRUCTIONS = <<~PROMPT.freeze
    You review an illustration for an illustrated story and record visual details that the story's continuity notes are missing, so later illustrations can match this one.

    You will receive the current visual notes (JSON), the story passage the illustration is for, and the illustration. Reply with JSON: {"characters": [...], "items": [...], "locations": [...]}, using the same field names as the notes.

    Rules:
    - List ONLY additions. For a character, item or place already in the notes that is visible in the illustration, include its name plus only the fields that are missing or empty in the notes, filled in from what you see. Leave out fields that are already filled, even if the illustration differs.
    - If a character, important item or place from the passage is visible but not in the notes, add it with what you can see.
    - Leave out anything you cannot see clearly. Empty lists are normal.

    #{WHAT_BELONGS_IN_NOTES}
  PROMPT

  def fill_notes_from_image(current_notes, image_data)
    data_url = "data:#{OpenaiService::IMAGE_CONTENT_TYPE};base64,#{Base64.strict_encode64(image_data)}"
    reply = OpenaiService.chat(
      [
        { role: "system", content: IMAGE_REVIEW_INSTRUCTIONS },
        { role: "user", content: [
          { type: "text", text: <<~MSG },
            Current visual notes:
            #{notes_json(current_notes)}

            Story passage:
            #{scene_text}
          MSG
          { type: "image_url", image_url: { url: data_url, detail: "low" } }
        ] }
      ],
      json: true
    )
    merge_changes(current_notes, sanitize_lists(reply), overwrite: false)
  rescue OpenaiService::ApiError, Faraday::Error, JSON::ParserError => e
    log "Image review failed (non-fatal, keeping notes from text): #{e.message}"
    current_notes
  end

  # --- Merging --------------------------------------------------------------

  # Applies model-reported changes to the notes. Entries are matched by name
  # (case-insensitive); unknown names are added. With overwrite: false only
  # blank fields are filled. Nothing is ever removed.
  def merge_changes(base, changes, overwrite:)
    merged = base.deep_dup
    NOTE_LISTS.each do |list|
      changes.fetch(list, []).each do |entry|
        existing = merged[list].find { |e| e["name"].to_s.strip.casecmp?(entry["name"].to_s.strip) }
        if existing
          entry.each do |field, value|
            next if field == "name"
            existing[field] = value if overwrite || existing[field].blank?
          end
        else
          merged[list] << entry
        end
      end
    end
    merged
  end

  # Keeps only well-formed entries (hashes with a name) and drops empty or
  # placeholder values like "unknown", so they never reach an image prompt.
  def sanitize_lists(raw)
    raw = raw.is_a?(Hash) ? raw : {}
    NOTE_LISTS.to_h do |list|
      entries = Array(raw[list]).filter_map do |entry|
        next unless entry.is_a?(Hash) && entry["name"].present?
        entry.reject { |_field, value| !value.is_a?(String) || value.match?(PLACEHOLDER_VALUE) }
      end
      [list, entries]
    end
  end

  def log(message)
    puts "MMMMMMMMMMMMMMMMMMMMMMMM [Illustration] #{message}"
  end
end
