import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui

// Live-ticking US national debt counter. Treasury's "Debt to the Penny"
// dataset only posts one closing figure per business day, so there is no
// true real-time feed (nobody publishes one, including us-debt-clock.com).
// This mirrors that site's approach: fetch a trailing window of closing
// balances, derive an average daily increase across it, then project the
// number forward every second from the last confirmed close.
BarWidget {
  id: root
  moduleName: "kmudiam.debt-clock"

  // 32 most recent business-day closes (~6-7 weeks). The rate is derived
  // from the oldest vs. newest of this window rather than just the last two
  // points -- Treasury's day-to-day figure occasionally dips (redemptions,
  // issuance timing), and a 2-point delta would briefly go negative and
  // tick the clock backwards. A multi-week window smooths that out.
  readonly property string sourceUrl: "https://api.fiscaldata.treasury.gov/services/api/fiscal_service/v2/accounting/od/debt_to_penny?sort=-record_date&page[size]=32"
  readonly property int refreshHours: Math.max(1, parseInt(setting("refreshHours", 6), 10) || 6)

  property bool haveData: false
  property bool fetchFailed: false
  property int retries: 0
  property double baseAmount: 0
  property double dailyRate: 0
  property double baseAnchorMs: 0
  property string asOfDate: ""
  property double nowMs: Date.now()

  readonly property double elapsedMs: haveData ? Math.max(0, nowMs - baseAnchorMs) : 0
  readonly property double projectedAmount: haveData ? baseAmount + dailyRate * (elapsedMs / 86400000) : 0

  // Full ticking figure for a horizontal bar, e.g. "$40,047,425,768,420".
  readonly property string fullText: haveData
    ? formatCurrency(projectedAmount)
    : (fetchFailed ? "US Debt: —" : "Loading debt…")

  // A vertical (left/right) bar is icon-width, so the full figure can't fit.
  // Stack a compact "$40.05" / "T" pair instead, the same way the built-in
  // clock widget stacks "HH" / "mm" for its own verticalFormat.
  readonly property string compactTrillions: haveData ? (projectedAmount / 1e12).toFixed(2) : ""
  readonly property var verticalLines: haveData
    ? ["$" + compactTrillions, "T"]
    : (fetchFailed ? ["US", "--"] : ["US", "…"])

  // The bar's tooltip box has no wrap/max-width -- it sizes to whatever
  // single line it's given, so this stays two short lines rather than one
  // long one (Text still honors an explicit \n even without wrapping).
  readonly property string tooltipText: haveData
    ? ("Treasury close " + asOfDate + " · +$" + (dailyRate / 1e9).toFixed(1) + "B/day\n"
       + "Click: refresh · Right-click: details · Middle-click: source")
    : "Fetching US Treasury debt data…"

  // Single-quote for safe embedding in the shell string passed to bar.run.
  // Our own formatted output can contain a literal "$", which under double
  // quotes bash would read as a positional parameter (e.g. "$40," -> "$4"
  // expands, silently eating the digit) -- single quotes avoid that.
  function shellQuote(s) {
    return "'" + String(s).replace(/'/g, "'\\''") + "'"
  }

  function sendDetailNotification() {
    if (!root.bar) return
    if (!haveData) {
      root.bar.run("omarchy-notification-send " + shellQuote("US Debt Clock") + " " + shellQuote("Still fetching Treasury data…"))
      return
    }
    var headline = formatCurrency(projectedAmount)
    var body = "Projected from Treasury's " + asOfDate + " close of " + formatCurrency(baseAmount)
      + " · trending +" + formatCurrency(dailyRate) + "/day"
    root.bar.run("omarchy-notification-send " + shellQuote(headline) + " " + shellQuote(body))
  }

  function formatCurrency(n) {
    var rounded = Math.floor(n)
    var sign = rounded < 0 ? "-" : ""
    var digits = String(Math.abs(rounded))
    var withCommas = digits.replace(/\B(?=(\d{3})+(?!\d))/g, ",")
    return sign + "$" + withCommas
  }

  // Whole days between two YYYY-MM-DD dates, UTC-anchored so DST/local
  // timezone offsets never shift the count by a day.
  function daysBetween(earlier, later) {
    return (Date.parse(later + "T00:00:00Z") - Date.parse(earlier + "T00:00:00Z")) / 86400000
  }

  function refresh() {
    if (!fetchProc.running) fetchProc.running = true
  }

  function scheduleRetry() {
    if (root.retries >= 5) return
    root.retries++
    retryTimer.restart()
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Process {
    id: fetchProc
    // --globoff: curl treats "[size]" in the query string as its own
    // range-globbing syntax otherwise and rejects the URL outright.
    command: ["curl", "-fsS", "--globoff", "--max-time", "10", root.sourceUrl]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var raw = String(text || "").trim()
        if (!raw) {
          root.fetchFailed = !root.haveData
          root.scheduleRetry()
          return
        }
        try {
          var parsed = JSON.parse(raw)
          var rows = (parsed && parsed.data) ? parsed.data : []
          if (rows.length < 2) throw new Error("not enough rows")

          var latest = rows[0]
          var oldest = rows[rows.length - 1]
          var latestAmt = parseFloat(latest.tot_pub_debt_out_amt)
          var oldestAmt = parseFloat(oldest.tot_pub_debt_out_amt)
          if (isNaN(latestAmt) || isNaN(oldestAmt)) throw new Error("bad amount")

          var days = root.daysBetween(oldest.record_date, latest.record_date)
          if (!(days > 0)) days = 1

          // Anchor at the start of the day *after* the latest close: that
          // close is a confirmed flat value at that boundary, and ticking
          // begins from there rather than double-counting part of the day
          // Treasury already reported. Floor the rate at zero: even a
          // multi-week window could in principle come out flat or slightly
          // negative (e.g. during a debt-ceiling standoff), and a debt
          // clock should hold rather than count backwards.
          root.dailyRate = Math.max(0, (latestAmt - oldestAmt) / days)
          root.baseAmount = latestAmt
          root.baseAnchorMs = Date.parse(latest.record_date + "T00:00:00Z") + 86400000
          root.asOfDate = latest.record_date
          root.haveData = true
          root.fetchFailed = false
          root.retries = 0
        } catch (e) {
          root.fetchFailed = !root.haveData
          root.scheduleRetry()
        }
      }
    }
  }

  Timer {
    id: retryTimer
    interval: 30000
    onTriggered: root.refresh()
  }

  Timer {
    id: refreshTimer
    interval: root.refreshHours * 3600000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  Timer {
    id: tickTimer
    interval: 1000
    running: true
    repeat: true
    onTriggered: root.nowMs = Date.now()
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.vertical ? "" : root.fullText
    labelVisible: !root.vertical
    hasVisualContent: root.vertical ? true : (root.fullText !== "")
    fixedHeight: root.vertical ? root.verticalLines.length * Style.bar.iconSlot : -1
    tooltipText: root.tooltipText

    onPressed: function(b) {
      if (b === Qt.RightButton)
        root.sendDetailNotification()
      else if (b === Qt.MiddleButton)
        Qt.openUrlExternally("https://www.usdebtclock.org/")
      else
        root.refresh()
    }

    Column {
      visible: root.vertical
      anchors.fill: parent

      Repeater {
        model: root.verticalLines

        OpticalGlyph {
          required property string modelData
          width: button.width
          height: Style.bar.iconSlot
          text: modelData
          fontFamily: button.fontFamily
          fontSize: modelData.length > 3 ? button.fontSize * 0.9 : button.fontSize
          color: button.foreground
        }
      }
    }
  }
}
