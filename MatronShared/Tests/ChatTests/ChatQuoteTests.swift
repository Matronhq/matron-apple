import XCTest
import MatronModels

/// Reply with a quote: the markdown a quote sends, its excerpt and escaping,
/// and the per-chat lists. The format matches the web app's, so a quoted
/// reply reads the same whichever app sent it.
final class ChatQuoteTests: XCTestCase {
    private func quote(_ text: String, seq: Int64 = 12, passage: Bool = false, convo: String = "c1") -> ChatQuote {
        ChatQuote(convoID: convo, seq: seq, author: "box-a", time: "2:02 PM", text: text, passage: passage)!
    }

    func testABlockIsTheLinkedAttributionABlankLineAndTheText() {
        XCTAssertEqual(quote("The build is ready.").block, """
            > [box-a, 2:02 PM](matron://convo/c1#seq-12)
            >
            > The build is ready\\.
            """)
    }

    func testSendPutsEachQuoteBeforeTheTypedText() {
        let a = quote("First.", seq: 1), b = quote("Second", seq: 2)
        XCTAssertEqual(ChatQuote.join([a, b], typed: "  Ship it.\n"), a.block + "\n\n" + b.block + "\n\nShip it.")
        XCTAssertEqual(ChatQuote.join([a], typed: "   "), a.block, "quotes alone, with nothing typed")
    }

    func testBlankLinesBecomeBareQuoteMarkers() {
        XCTAssertEqual(quote("One\n\nTwo").block.components(separatedBy: "\n").suffix(3), ["> One", ">", "> Two"])
    }

    func testPunctuationIsEscapedSoTheQuoteShowsAsWritten() {
        XCTAssertEqual(ChatQuote.escapeLine("*a* __b__ [x](y) # h `c` ~d~ <b>"),
                       "\\*a\\* \\_\\_b\\_\\_ \\[x\\]\\(y\\) \\# h \\`c\\` \\~d\\~ \\<b&gt;")
        XCTAssertEqual(ChatQuote.escapeLine("    indented"), "indented", "an indent never makes a code block")
    }

    func testBareAddressesStayRawSoTheyStillLink() {
        XCTAssertEqual(ChatQuote.escapeLine("See https://example.com/a_b?c=1 now."),
                       "See https://example.com/a_b?c=1 now\\.")
        XCTAssertEqual(ChatQuote.escapeLine("www.example.com/x_y"), "www.example.com/x_y")
    }

    func testTheAttributionDropsBracketsAndLineBreaks() {
        let q = ChatQuote(convoID: "c1", seq: 3, author: "box [a]\nb", time: "9:00 AM", text: "Hi")!
        XCTAssertTrue(q.block.hasPrefix("> [box a b, 9:00 AM](matron://convo/c1#seq-3)"))
    }

    func testTheConversationIdIsPercentEncodedInTheLink() {
        XCTAssertEqual(ChatQuote.link(convoID: "room a/b", seq: 7), "matron://convo/room%20a%2Fb#seq-7")
    }

    func testAWholeMessageIsCutAtAWordWithAnEllipsis() {
        let long = Array(repeating: "word", count: 100).joined(separator: " ")
        let q = quote(long)
        XCTAssertTrue(q.text.hasSuffix("word…"))
        XCTAssertLessThanOrEqual(q.text.count, ChatQuote.wholeMessageChars + 1)
    }

    func testAPassageKeepsUpTo2000Characters() {
        let text = String(repeating: "a", count: 1500)
        XCTAssertEqual(quote(text, passage: true).text, text)
        XCTAssertEqual(quote(text).text.count, ChatQuote.wholeMessageChars + 1, "a whole message is cut")
    }

    func testTheExcerptTidiesBlankRunsAndTrailingSpaces() {
        XCTAssertEqual(ChatQuote.excerpt("a  \r\nb\n\n\n\nc  ", max: 100), "a\nb\n\nc")
    }

    func testNothingToQuoteMakesNoQuote() {
        XCTAssertNil(ChatQuote(convoID: "c1", seq: 1, author: "a", time: "t", text: " \n "))
    }

    // MARK: Lists

    func testAListTakesThreeQuotesAndRefusesDuplicates() {
        var lists = ChatQuoteLists()
        XCTAssertEqual(lists.add(quote("one", seq: 1)), .added)
        XCTAssertEqual(lists.add(quote("one", seq: 1)), .duplicate)
        XCTAssertEqual(lists.add(quote("two", seq: 2)), .added)
        XCTAssertEqual(lists.add(quote("three", seq: 3)), .added)
        XCTAssertEqual(lists.add(quote("four", seq: 4)), .full)
        XCTAssertEqual(lists.quotes(in: "c1").map(\.seq), [1, 2, 3])
    }

    func testEachChatKeepsItsOwnList() {
        var lists = ChatQuoteLists()
        _ = lists.add(quote("one", convo: "c1"))
        _ = lists.add(quote("two", convo: "c2"))
        XCTAssertEqual(lists.quotes(in: "c1").map(\.text), ["one"])
        XCTAssertEqual(lists.quotes(in: "c2").map(\.text), ["two"])
    }

    func testRemoveLastTakesTheNewest() {
        var lists = ChatQuoteLists()
        _ = lists.add(quote("one", seq: 1))
        _ = lists.add(quote("two", seq: 2))
        XCTAssertTrue(lists.removeLast(in: "c1"))
        XCTAssertEqual(lists.quotes(in: "c1").map(\.seq), [1])
        XCTAssertTrue(lists.removeLast(in: "c1"))
        XCTAssertFalse(lists.removeLast(in: "c1"))
    }

    func testASlashCommandGoesAsTypedAndTheQuotesWait() {
        var lists = ChatQuoteLists()
        _ = lists.add(quote("one"))
        let send = lists.send("  /compact", in: "c1")
        XCTAssertEqual(send.text, "  /compact")
        XCTAssertEqual(send.sent, [])
    }

    func testClearingAfterASendKeepsQuotesAddedMeanwhile() {
        var lists = ChatQuoteLists()
        _ = lists.add(quote("one", seq: 1))
        let send = lists.send("Yes", in: "c1")
        XCTAssertEqual(send.text, quote("one", seq: 1).block + "\n\nYes")
        _ = lists.add(quote("two", seq: 2))
        lists.clear(send.sent, in: "c1")
        XCTAssertEqual(lists.quotes(in: "c1").map(\.seq), [2])
    }

    func testABangCommandGoesAsTypedToo() {
        var lists = ChatQuoteLists()
        _ = lists.add(quote("one"))
        XCTAssertEqual(lists.send("!compact", in: "c1").sent, [])
    }

    /// A send clears the chips it carried, not a chip quoting the same text
    /// added again while it was on its way.
    func testClearingLeavesAChipAddedAgainMeanwhile() {
        var lists = ChatQuoteLists()
        let first = quote("one", seq: 1)
        _ = lists.add(first)
        let send = lists.send("Yes", in: "c1")
        lists.remove(first)
        let again = quote("one", seq: 1)
        _ = lists.add(again)
        lists.clear(send.sent, in: "c1")
        XCTAssertEqual(lists.quotes(in: "c1"), [again])
    }

    func testWithoutQuotesASendIsTheTypedText() {
        XCTAssertEqual(ChatQuoteLists().send("Hello", in: "c1"), QuotedSend(text: "Hello", sent: []))
    }
}

/// What a whole message quotes.
final class ChatQuotePlainTextTests: XCTestCase {
    func testMarkupBecomesTheWordsItShows() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "## Done\n**Bold** and `code` and [a link](https://example.com)."),
                       "Done\nBold and code and a link.")
    }

    func testTheQuotesAMessageOpensWithAreLeftOut() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "> [box-a, 2:02 PM](matron://convo/c1#seq-1)\n>\n> Old\n\nNew reply"),
                       "New reply")
    }

    func testAMessageThatIsOnlyAQuoteIsQuotedInFull() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "> Only this"), "Only this")
    }

    func testIndentedCodeIsNotAnOpeningQuote() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "    > output.txt\n\nExplanation"), "> output.txt\n\nExplanation")
    }

    func testOnlyAMatchingFenceCloses() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "Run:\n```\n~~~example\n```\nDone."), "Run:\n~~~example\nDone.")
    }

    func testAnIndentedDelimiterDoesNotCloseTheFence() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "Run:\n```\nfoo\n    ```\n> # x\n```\nDone."),
                       "Run:\nfoo\n    ```\n> # x\nDone.")
    }

    func testAFourSpaceLineContinuingAParagraphIsNotCode() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "Hello\n    **world**"), "Hello\nworld")
    }

    func testIndentedCodeRunsOnAndMayFollowAHeading() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "## Steps\n    make *all*\n    make **test**\nDone."),
                       "Steps\nmake *all*\nmake **test**\nDone.")
    }

    func testABareHeadingMayBeFollowedByCode() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "##\n    make *all*"), "\nmake *all*")
    }

    func testAnIndentedHashInAParagraphIsNotAHeading() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "Hello\n    # not a heading\n    **world**"),
                       "Hello\n# not a heading\nworld")
    }

    func testATabIndentsLikeFourSpaces() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "Hi\n\n\t##\n\t**b**"), "Hi\n\n##\n**b**")
    }

    func testCodeFencesKeepTheirLines() {
        XCTAssertEqual(ChatQuote.plainText(fromMarkdown: "Run:\n```\nmake *all*\n```"), "Run:\nmake *all*")
    }
}
