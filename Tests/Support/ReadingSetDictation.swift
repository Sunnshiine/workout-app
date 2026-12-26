@testable import WorkoutTracker

extension SetDictation {
    /// A Dictation whose recording engine reads every press as `transcript`, the Recording
    /// Transcript that decides it. Its records stay in memory.
    ///
    /// Its clock moves only when a test advances it, so the Decision Deadline never passes while a
    /// loaded test run holds the read's answer on the main actor (#1246). A test that needs time to
    /// pass hands in the clock it advances.
    convenience init(transcriber: any SetTranscriber, reading transcript: String, clock: ManualListeningClock = ManualListeningClock()) {
        self.init(
            transcriber: transcriber,
            reader: CannedRecordingTranscriber(answering: .heard(transcript, segments: [])),
            journal: DictationJournal(storage: .inMemory),
            clock: clock
        )
    }
}
