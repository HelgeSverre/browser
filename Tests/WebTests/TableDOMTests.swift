import Foundation
import Networking
import Testing
import Web

/// HTML table interfaces (HTML §4.9): section accessors, row ordering and
/// row and cell insertion.
@Suite struct TableDOMTests {
    private let url = URL(string: "https://example.org/")!

    /// Run `checks`, which pushes a message to `failures` for each failed
    /// assertion, and return the page title: "ok" or the joined failures.
    private func run(_ checks: String) async throws -> String {
        let page = Page(
            html: """
                <title>pending</title><script>
                  const failures = [];
                  const check = (value, message) => { if (!value) failures.push(message); };
                  const throwsName = (name, action) => {
                    try { action(); return false; } catch (error) { return error.name === name; }
                  };
                  try {
                \(checks)
                  } catch (error) { failures.push("threw " + error); }
                  document.title = failures.length ? failures.join("; ") : "ok";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    @Test func sectionAccessorsCreateReplaceAndDeleteTheFirstMatchingChild() async throws {
        let title = try await run(
            """
            const table = document.createElement("table");
            check(table.caption === null && table.tHead === null && table.tFoot === null, "initial");
            check(table.tBodies.length === 0 && table.rows.length === 0, "initial collections");
            table.appendChild(document.createElement("colgroup"));
            const body = table.appendChild(document.createElement("tbody"));
            const foot = table.createTFoot();
            const head = table.createTHead();
            const caption = table.createCaption();
            check(table.createCaption() === caption && table.createTHead() === head, "create returns existing");
            const order = Array.from(table.children, e => e.localName).join();
            check(order === "caption,colgroup,thead,tbody,tfoot", "order " + order);
            table.tHead = head;
            table.caption = caption;
            check(table.children.length === 5 && table.firstChild === caption, "reassignment keeps the tree");
            check(throwsName("HierarchyRequestError", () => { table.tHead = foot; }), "tHead rejects tfoot");
            check(throwsName("TypeError", () => { table.caption = body; }), "caption rejects tbody");
            const replacement = document.createElement("thead");
            table.tHead = replacement;
            check(table.tHead === replacement && !head.parentNode, "tHead replaces the old header");
            table.tFoot = null;
            check(table.tFoot === null && !foot.parentNode, "null tFoot removes the footer");
            const second = table.createTBody();
            check(second.previousSibling === body && table.tBodies[1] === second, "createTBody follows tbody");
            table.appendChild(replacement);
            table.tHead = replacement;
            check(table.children[2] === replacement, "tHead setter repositions an existing thead");
            const movedFoot = table.insertBefore(document.createElement("tfoot"), body);
            table.tFoot = movedFoot;
            check(table.lastChild === movedFoot, "tFoot setter repositions an existing tfoot");
            table.deleteCaption(); table.deleteTHead(); table.deleteTFoot();
            check(table.caption === null && table.tHead === null, "deleted");
            check(table.tBodies.length === 2, "live tBodies");
            """
        )
        #expect(title == "ok")
    }

    @Test func rowsListHeaderThenBodyThenFooterRows() async throws {
        let title = try await run(
            """
            const table = document.createElement("table");
            const first = table.insertRow();
            check(first.parentNode.localName === "tbody" && first.parentNode.parentNode === table,
              "insertRow creates a tbody");
            const rows = table.rows;
            const footRow = table.createTFoot().insertRow(0);
            const direct = table.appendChild(document.createElement("tr"));
            const headRow = document.createElement("tr");
            table.insertBefore(document.createElement("thead"), table.firstChild).appendChild(headRow);
            const order = [headRow, first, direct, footRow];
            check(rows.length === 4 && order.every((row, i) => rows[i] === row), "rows order");
            check(order.map(row => row.rowIndex).join() === "0,1,2,3", "rowIndex");
            check(order.map(row => row.sectionRowIndex).join() === "0,0,2,0", "sectionRowIndex");
            const inserted = table.insertRow(1);
            check(inserted.parentNode === first.parentNode && inserted.nextSibling === first,
              "insertRow before the indexed row");
            const appended = table.insertRow(-1);
            check(appended.parentNode === footRow.parentNode && rows[rows.length - 1] === appended,
              "insertRow(-1) appends to the last row's parent");
            check(throwsName("IndexSizeError", () => table.insertRow(rows.length + 1)), "insert range");
            check(throwsName("IndexSizeError", () => table.deleteRow(rows.length)), "delete range");
            check(throwsName("TypeError", () => table.deleteRow()), "deleteRow requires an argument");
            const appendedByUndefined = table.insertRow(undefined);
            check(rows[rows.length - 1] === appendedByUndefined, "insertRow(undefined) defaults to -1");
            table.deleteRow(-1);
            table.deleteRow(-1);
            table.deleteRow(undefined);
            check(!appended.parentNode && !headRow.parentNode && rows.length === 4, "deleteRow(undefined) deletes 0");
            check(document.createElement("tr").rowIndex === -1, "detached rowIndex");
            const section = table.tBodies[0];
            const sectionRow = section.insertRow(0);
            check(section.rows[0] === sectionRow && section.rows.length === 3, "section insertRow");
            section.deleteRow(-1);
            check(section.rows.length === 2 && !first.parentNode, "section deleteRow");
            """
        )
        #expect(title == "ok")
    }

    @Test func rowCellsAreLiveAndIndexed() async throws {
        let title = try await run(
            """
            const row = document.createElement("tr");
            const cells = row.cells;
            const header = row.appendChild(document.createElement("th"));
            row.appendChild(document.createElement("span"));
            const last = row.insertCell(undefined);
            const first = row.insertCell(0);
            check(first.localName === "td" && cells.length === 3, "insertCell");
            check([first, header, last].map(cell => cell.cellIndex).join() === "0,1,2", "cellIndex");
            check(throwsName("IndexSizeError", () => row.insertCell(4)), "insertCell range");
            check(throwsName("TypeError", () => row.deleteCell()), "deleteCell requires an argument");
            row.deleteCell(undefined);
            row.deleteCell(-1);
            check(cells.length === 1 && cells[0] === header && first.cellIndex === -1, "deleteCell(undefined) deletes 0");
            check(throwsName("IndexSizeError", () => row.deleteCell(1)), "deleteCell range");
            """
        )
        #expect(title == "ok")
    }
}
