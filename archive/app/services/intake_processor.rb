# Deals with one drop (IntakeBatch), start to finish. Every file ends as an IntakeItem that says
# what became of it; one bad file never stops the rest.
#
#   1. Archives are unpacked in place (zip, tar and its compressed forms, 7z, rar), safely:
#      nothing outside the batch can be written, links are discarded, size and count are capped.
#   2. Anything that is not audio is rejected and listed. Audio is confirmed by decoding its
#      headers (ffprobe), not by trusting the file name.
#   3. A file already in the library (same bytes) is a duplicate: listed, not imported.
#   4. Every file is measured and fingerprinted (AudioAudit): its verdict (ok / weak / flawed / bad)
#      and the numbers behind it, the same checks the whole library was audited with.
#   5. The files of each folder are identified together against MusicBrainz (MusicbrainzMatcher).
#      A file its tags cannot place is identified by its sound when AcoustID knows it (AcoustidClient).
#   6. The tags are rewritten in the standard layout (TagWriter): MusicBrainz's values where the
#      file was identified, the file's own values otherwise. The untouched original is kept in
#      originals/ for Intake::KEEP_ORIGINALS (not for a watched folder: that folder is the original).
#   7. The file becomes a Song: stored, its tags recorded (song_file_tags), filed by LibraryImporter,
#      its measurement kept.
#   8. The song is merged with the library's other copies of the same recording (SongMerger): the
#      better copy plays and the other is hidden onto it, nothing deleted. The item's outcome says
#      which: new, better, not_better.
#
# Songs arrive without audio analysis; `Song.awaiting_analysis` is the reserve the offline
# analysis run works through.
#
# Safe to run again on a batch that was interrupted: the work directory holds exactly what is
# still to do, and finished items are skipped.
class IntakeProcessor
  FORMATS = { "oga" => "ogg", "opus" => "ogg" }.freeze   # Song#file_format for extensions outside its list
  # files of one folder measured at once (each a low-priority process; bigballs has 12 threads)
  MEASURE_WORKERS = (ENV["INTAKE_MEASURE_WORKERS"].presence || 8).to_i.clamp(1, 32)

  def initialize(batch, mirror: MusicbrainzMirror.default, acoustid: AcoustidClient.default, log: Rails.logger)
    @batch = batch
    @mirror = mirror
    @acoustid = acoustid
    @log = log
  end

  def run
    FileUtils.mkdir_p(work)
    if File.directory?(@batch.incoming_dir)
      Dir.children(@batch.incoming_dir).each { |c| FileUtils.mv(@batch.incoming_dir.join(c), work.join(c)) }
      FileUtils.rm_rf(@batch.incoming_dir)
    end
    unpack_archives
    files = Dir.glob("**/*", File::FNM_DOTMATCH, base: work).select { |f| File.file?(work.join(f)) && !File.symlink?(work.join(f)) }.sort
    ready = files.filter_map { |rel| examine(rel) }
    ready.group_by { |f| File.dirname(f[:rel]) }.each_value { |folder| import_folder(folder) }
    FileUtils.rm_rf(work)
    @batch.update!(status: "done", finished_at: Time.current, error: nil)
  rescue StandardError => e
    @log.error "[Intake] batch #{@batch.id}: #{e.class}: #{e.message}\n#{e.backtrace.first(8).join("\n")}"
    @batch.update!(status: "done", finished_at: Time.current, error: "#{e.class}: #{e.message}")
  ensure
    @mirror&.close
  end

  private

  def work = @batch.work_dir

  def item(rel) = IntakeItem.find_or_initialize_by(intake_batch_id: @batch.id, relative_path: rel)

  def settle(rel, status, message = nil, **attrs)
    record = item(rel)
    record.update!(status: status, message: message, **attrs)
    record
  end

  # --- 1. archives ---

  def unpack_archives
    Intake::MAX_NESTING.times do
      archives = Dir.glob("**/*", base: work).select { |f| File.file?(work.join(f)) && Intake.archive?(f) }
      break if archives.empty?
      archives.each { |rel| unpack(rel) }
    end
    # an archive still packed after MAX_NESTING levels is rejected by examine as "not audio"
  end

  def unpack(rel)
    path = work.join(rel)
    size = File.size(path)
    target = work.join(rel.sub(Intake::ARCHIVES, "") + ".unpacked")
    listing, err, status = Open3.capture3("bsdtar", "-tvf", path.to_s)
    raise "cannot be read as an archive (#{err.lines.last.to_s.strip})" unless status.success?
    entries = listing.lines
    total = entries.sum { |l| l.split[4].to_i }
    raise "holds #{entries.size} entries; the limit is #{Intake::MAX_ARCHIVE_ENTRIES}" if entries.size > Intake::MAX_ARCHIVE_ENTRIES
    raise "unpacks to #{total / 1.gigabyte} GB; the limit is #{Intake::MAX_ARCHIVE_BYTES / 1.gigabyte} GB" if total > Intake::MAX_ARCHIVE_BYTES

    FileUtils.mkdir_p(target)
    # bsdtar refuses absolute paths, ".." and writing through links unless told otherwise
    _out, err, status = Open3.capture3("bsdtar", "-xf", path.to_s, "-C", target.to_s, "--no-same-owner", "--no-same-permissions")
    raise "could not be unpacked (#{err.lines.last.to_s.strip})" unless status.success?
    Dir.glob("**/*", File::FNM_DOTMATCH, base: target).each do |f|
      full = target.join(f)
      File.symlink?(full) || !(File.file?(full) || File.directory?(full)) ? FileUtils.rm_f(full) : File.chmod(File.directory?(full) ? 0o755 : 0o644, full)
    end
    keep_original(rel, move: true)
    settle(rel, "expanded", "#{entries.count { |l| !l.start_with?('d') }} files inside", byte_size: size)
  rescue StandardError => e
    FileUtils.rm_rf(target) if target
    FileUtils.rm_f(path)
    settle(rel, "rejected", "Archive #{e.message}", byte_size: size)
  end

  # --- 2 and 3. one file: is it audio, is it new? Returns what import needs, or nil when settled ---

  def examine(rel)
    path = work.join(rel)
    record = item(rel)
    return (FileUtils.rm_f(path); nil) if record.persisted? && record.status != "received"   # settled in an interrupted run
    size = File.size(path)
    reason = not_wanted(rel, path, size)
    return (settle(rel, "rejected", reason, byte_size: size); FileUtils.rm_f(path); nil) if reason

    checksum = Digest::MD5.file(path).base64digest
    if (song = existing_song(checksum))
      settle(rel, "duplicate", "Already in the library (identical file)", byte_size: size, checksum: checksum, song: song)
      FileUtils.rm_f(path)
      return nil
    end
    if (@seen ||= {})[checksum]
      settle(rel, "duplicate", "The same file is in this drop twice (#{@seen[checksum]})", byte_size: size, checksum: checksum)
      FileUtils.rm_f(path)
      return nil
    end
    @seen[checksum] = rel
    tags = TagScanner.scan(path)
    raise "unreadable (#{tags['scan_error']})" if tags["scan_error"].present?
    settle(rel, "received", nil, byte_size: size, checksum: checksum)
    { rel: rel, path: path, tags: tags, checksum: checksum }
  rescue StandardError => e
    settle(rel, "failed", e.message.first(500), byte_size: size)
    FileUtils.rm_f(path)
    nil
  end

  def not_wanted(rel, path, size)
    ext = File.extname(rel).delete(".").downcase
    return "Empty file" if size.zero?
    return "Not audio (#{ext.presence || 'no extension'})" unless Intake.audio?(rel)
    out, _err, status = Open3.capture3("ffprobe", "-v", "error", "-show_entries", "stream=codec_type:stream_disposition=attached_pic",
                                       "-of", "json", path.to_s)
    streams = status.success? ? JSON.parse(out).fetch("streams", []) : []
    return "Not playable audio, whatever its name says" if streams.none? { |s| s["codec_type"] == "audio" }
    return "A video file" if streams.any? { |s| s["codec_type"] == "video" && s.dig("disposition", "attached_pic") != 1 }
    nil
  end

  # A song whose stored file, or whose file as it was first dropped, has these bytes.
  def existing_song(checksum)
    Song.joins(audio_file_attachment: :blob).find_by(active_storage_blobs: { checksum: checksum }) ||
      IntakeItem.where(checksum: checksum, status: "imported").where.not(song_id: nil).first&.song
  end

  # --- 4 to 8. a folder's worth of new audio ---

  def import_folder(folder)
    measure_all(folder)
    matches = begin
      @mirror ? MusicbrainzMatcher.new(@mirror).match(folder.map { |f| { id: f[:rel], tags: f[:tags] } }) : {}
    rescue StandardError => e
      @log.warn "[Intake] MusicBrainz unavailable for #{File.dirname(folder.first[:rel])}: #{e.class}: #{e.message}"
      {}
    end
    identify_by_sound(folder, matches)
    # tagging is file work only (each file decoded twice to prove the audio did not change): done side
    # by side like the measuring; filing into the library then goes one file at a time
    in_parallel(folder) { |file| prepare(file, matches[file[:rel]]) }
    folder.each { |file| import(file, matches[file[:rel]]) }
  end

  # Measures the folder's files MEASURE_WORKERS at a time. Measuring is a subprocess per file, so the
  # threads only wait; nothing here touches the database.
  def measure_all(folder) = in_parallel(folder) { |file| file[:audit] = audit(file) }

  def in_parallel(folder)
    queue = Queue.new
    folder.each { |f| queue << f }
    Array.new([ MEASURE_WORKERS, folder.size ].min) do
      Thread.new do
        while (file = (queue.pop(true) rescue nil))
          yield file
        end
      end
    end.each(&:join)
  end

  # Everything about one file that touches only the file: the original kept, the tags rewritten and read
  # back. Errors are kept for import, which reports them for that file.
  def prepare(file, match)
    # MusicBrainz's values where it knows the file; what MusicBrainz does not describe (genre, composer,
    # language) stays as the file had it
    file[:wanted] = file[:tags].merge(match.to_h.except("match").compact)
    keep_original(file[:rel], move: false) unless @batch.watched?
    file[:note] = retag(file[:path], file[:wanted])
    file[:final] = TagScanner.scan(file[:path])
  rescue StandardError => e
    file[:error] = e
  end

  # The file's measurement (lib/audio_audit), or nil when it cannot be measured: it is then imported
  # without one, and not merged.
  def audit(file)
    AudioAudit.measure(file[:path], format_of(file[:rel]))
  rescue AudioAudit::Error => e
    @log.warn "[Intake] #{file[:rel]}: not measured: #{e.message}"
    nil
  end

  # Files MusicBrainz could not place by their tags, looked up by their sound.
  def identify_by_sound(folder, matches)
    return unless @mirror && @acoustid
    matcher = MusicbrainzMatcher.new(@mirror)
    folder.each do |file|
      next if matches[file[:rel]]
      print = file[:audit]&.dig("acoustid")
      next unless print
      @acoustid.recording_ids(print["fingerprint"], print["duration"]).each do |gid|
        found = matcher.match_recording(gid, file[:tags])
        if found
          matches[file[:rel]] = found
          break
        end
      end
    end
  rescue StandardError => e
    @log.warn "[Intake] AcoustID lookup failed: #{e.class}: #{e.message}"
  end

  def import(file, match)
    rel, path = file[:rel], file[:path]
    raise file[:error] if file[:error]
    wanted, note = file[:wanted], file[:note]

    # stored first and outright: inside the transaction Active Storage would put off the upload until
    # commit, by which time the file is closed
    blob = File.open(path, "rb") do |io|
      ActiveStorage::Blob.create_and_upload!(io: io, filename: File.basename(rel), content_type: Marcel::MimeType.for(Pathname.new(path)), identify: false)
    end
    song = Song.transaction do
      created = Song.create!(title: wanted["title"].presence&.first(200) || File.basename(rel, ".*").first(200), user: @batch.user,
                             original_filename: File.basename(rel).first(255), processing_status: "processing",
                             file_format: format_of(rel), file_size: File.size(path))
      created.audio_file.attach(blob)
      final = file[:final]
      created.create_file_tag!(final.slice(*SongFileTag.column_names).except("id", "song_id").merge(
        blob_key: blob.key, blob_checksum: blob.checksum, scanned_at: Time.current))
      LibraryImporter.new(created, final, musicbrainz: @mirror).apply!
    end
    identified = match ? match.dig("match", "method") : "tags"
    note ||= "Not found in MusicBrainz; filed under the file's own tags" unless match
    outcome, merged = merge(song, path, file[:audit])
    settle(rel, "imported", [ note, merged ].compact.join(" ").presence, song: song, identified: identified,
           match_score: match&.dig("match", "score"), outcome: outcome)
  rescue StandardError => e
    @log.error "[Intake] #{rel}: #{e.class}: #{e.message}"
    blob&.purge if blob && !blob.attachments.exists?
    settle(rel, "failed", "#{e.class.name.demodulize}: #{e.message}".first(500))
  ensure
    FileUtils.rm_f(path)
  end

  # Keeps the measurement and merges the song with the library's other copies. Returns [outcome, note].
  # A failure here never undoes the import: the song stays, live and unmerged, and the log says why.
  def merge(song, path, audit)
    return [ nil, "Not measured, so not compared with the library's other copies." ] unless audit
    measurement = AudioAudit.measure_song!(song, path, json: audit)
    SongIssue.record_quality!(song, measurement, source: "intake")
    result = SongMerger.new(source: "intake", log: @log).merge(song)
    [ result.outcome, merge_note(result, measurement) ]
  rescue StandardError => e
    @log.error "[Intake] merging #{song.id}: #{e.class}: #{e.message}"
    [ nil, "Not compared with the library's other copies (#{e.class.name.demodulize})." ]
  end

  def merge_note(result, measurement)
    quality = measurement.verdict == "ok" ? nil : "#{measurement.verdict.capitalize}: #{measurement.problems.map { |p| p['text'] }.join('; ')}."
    note = case result.outcome
    when "better"
      n = result.others.size
      "Better than the library's #{n == 1 ? 'copy' : "#{n} copies"} (#{result.why}); #{n == 1 ? 'it now plays' : 'they now play'} as this one."
    when "not_better"
      "Kept, hidden: the library's copy on \"#{result.canonical.album&.title || 'no album'}\" is as good or better (#{result.why})."
    end
    [ note, quality ].compact.join(" ").presence
  end

  # Returns a note for the item when the tags could not be rewritten (the file is imported as it came).
  def retag(path, wanted)
    TagWriter.write(path, wanted) == :unsupported ? "Tags not rewritten: this format has no tag standard" : nil
  rescue TagWriter::Error => e
    "Tags not rewritten (#{e.message}); the file was stored as it arrived"
  end

  def format_of(rel)
    ext = File.extname(rel).delete(".").downcase
    FORMATS.fetch(ext, ext)
  end

  def keep_original(rel, move:)
    target = @batch.originals_dir.join(rel)
    FileUtils.mkdir_p(target.dirname)
    move ? FileUtils.mv(work.join(rel), target) : FileUtils.cp(work.join(rel), target)
  end
end
