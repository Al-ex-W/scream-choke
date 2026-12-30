import Foundation

/// What the thread is told: once when it is created, then around every question.
public enum AskPrompt {
    public static let threadTitle = "scream-choke Ask"

    /// The thread's first message. It asks for nothing, so it is safe in any permission mode.
    public static let setup = """
    <scream_choke_setup>
      <purpose>This thread answers quick spoken questions from scream-choke, a dictation app in the Mac menu bar. It is one ongoing conversation, so remember what was said earlier.</purpose>
      <format>Each question arrives in a <scream_choke_query> tag that says where it came from, what type of query it is and what answer is expected. Only the text in <question> was spoken by the user.</format>
      <answers>Answer first, in one to three short sentences of plain text. No preamble, no Markdown. Go longer only when asked to.</answers>
      <limits>Use tools only when the question needs them. Never change files or run commands unless the question clearly asks for it.</limits>
    </scream_choke_setup>
    Reply with just: Ready
    """

    public static func query(_ question: String) -> String {
        """
        <scream_choke_query>
          <source>Spoken into scream-choke's small pop-up panel, which opens over whatever app the user is in when they double-tap and hold its key. Transcribed automatically, so a word may be misheard; go with the likeliest meaning.</source>
          <type>Quick question</type>
          <expected_answer>One to three short sentences of plain text, shown in that same small panel.</expected_answer>
          <question>\(escape(question))</question>
        </scream_choke_query>
        """
    }

    /// Keeps spoken text from closing the tag it sits in.
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
