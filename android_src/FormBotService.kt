package com.formai.bot

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Context
import android.content.SharedPreferences
import android.graphics.Path
import android.graphics.Rect
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import org.json.JSONArray
import org.json.JSONObject

class Job(
    val no: Int,
    val q: String,
    val type: String,
    val options: List<String>,
    val answers: List<String>
) {
    var done = false
    val clicked = HashSet<String>()
}

class Nd(val node: AccessibilityNodeInfo, val r: Rect, val label: String, val cls: String)

class FormBotService : AccessibilityService() {
    private val h = Handler(Looper.getMainLooper())
    private lateinit var prefs: SharedPreferences
    private var lastCmd = ""
    private var running = false
    private var jobs: List<Job> = emptyList()
    private var autoNext = true
    private var autoSubmit = false
    private var lastSig = ""
    private var sameSig = 0
    private var lastWasSwipe = false
    private var dd: Job? = null
    private var ddTries = 0
    private var steps = 0
    private var waitTicks = 0

    private val loop = object : Runnable {
        override fun run() {
            try {
                tick()
            } catch (e: Exception) {
                if (running) {
                    running = false
                    status("Error: ${e.message}")
                }
            }
            h.postDelayed(this, if (running) 700L else 700L)
        }
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        prefs = getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        lastCmd = prefs.getString("flutter.bot_cmd", "") ?: ""
        h.removeCallbacks(loop)
        h.post(loop)
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}
    override fun onInterrupt() {}
    override fun onDestroy() {
        h.removeCallbacks(loop)
        super.onDestroy()
    }

    private fun status(msg: String) {
        prefs.edit().putString("flutter.bot_status", msg).apply()
    }

    private fun finish(msg: String) {
        running = false
        status(msg)
    }

    private fun tick() {
        prefs.edit().putLong("flutter.bot_alive", System.currentTimeMillis()).apply()
        val cmd = prefs.getString("flutter.bot_cmd", "") ?: ""
        if (cmd != lastCmd) {
            lastCmd = cmd
            if (cmd.startsWith("start")) {
                startJob()
            } else if (cmd.startsWith("stop")) {
                running = false
                status("Dihentikan.")
            }
        }
        if (running) step()
    }

    private fun strs(a: JSONArray): List<String> = (0 until a.length()).map { a.getString(it) }

    private fun startJob() {
        val raw = prefs.getString("flutter.bot_job", null)
        if (raw == null) {
            status("Error: data jawaban kosong.")
            return
        }
        val o = JSONObject(raw)
        autoNext = o.optBoolean("autoNext", true)
        autoSubmit = o.optBoolean("autoSubmit", false)
        val arr = o.getJSONArray("jobs")
        val list = ArrayList<Job>()
        for (i in 0 until arr.length()) {
            val j = arr.getJSONObject(i)
            list.add(
                Job(
                    j.getInt("no"), j.getString("q"), j.getString("type"),
                    strs(j.getJSONArray("options")), strs(j.getJSONArray("answers"))
                )
            )
        }
        jobs = list
        running = true
        lastSig = ""
        sameSig = 0
        lastWasSwipe = false
        dd = null
        ddTries = 0
        steps = 0
        waitTicks = 0
        status("Bot mulai: ${jobs.size} jawaban. Mencari form di layar...")
    }

    // ---------- util ----------
    private fun norm(s: String): String = s.lowercase().filter { it.isLetterOrDigit() }

    private fun isOpt(n: Nd): Boolean =
        n.cls.contains("RadioButton") || n.cls.contains("CheckBox") || n.node.isCheckable

    private fun flatten(root: AccessibilityNodeInfo): List<Nd> {
        val out = ArrayList<Nd>()
        fun walk(n: AccessibilityNodeInfo?, d: Int) {
            if (n == null || d > 60) return
            if (n.isVisibleToUser) {
                val r = Rect()
                n.getBoundsInScreen(r)
                val label = (n.text?.toString() ?: n.contentDescription?.toString() ?: "").trim()
                out.add(Nd(n, r, label, n.className?.toString() ?: ""))
            }
            for (i in 0 until n.childCount) walk(n.getChild(i), d + 1)
        }
        walk(root, 0)
        return out
    }

    private fun targetRoot(): AccessibilityNodeInfo? {
        val own = packageName
        try {
            val ws = windows.filter { it.type == AccessibilityWindowInfo.TYPE_APPLICATION }
                .sortedByDescending { it.layer }
            for (w in ws) {
                val r = w.root ?: continue
                if (r.packageName?.toString() != own) return r
            }
        } catch (e: Exception) {
        }
        val r = rootInActiveWindow
        return if (r != null && r.packageName?.toString() != own) r else null
    }

    private fun findInAllWindows(text: String): Nd? {
        val k = norm(text)
        if (k.isEmpty()) return null
        val roots = ArrayList<AccessibilityNodeInfo>()
        try {
            for (w in windows) w.root?.let { roots.add(it) }
        } catch (e: Exception) {
        }
        rootInActiveWindow?.let { roots.add(it) }
        for (r in roots) {
            val hit = flatten(r).firstOrNull { norm(it.label) == k }
            if (hit != null) return hit
        }
        return null
    }

    private fun click(n: Nd): Boolean {
        var cur: AccessibilityNodeInfo? = n.node
        var d = 0
        while (cur != null && d < 5) {
            if (cur.isClickable && cur.performAction(AccessibilityNodeInfo.ACTION_CLICK)) return true
            cur = cur.parent
            d++
        }
        tap(n.r.centerX().toFloat(), n.r.centerY().toFloat())
        return true
    }

    private fun tap(x: Float, y: Float) {
        val p = Path()
        p.moveTo(x, y)
        dispatchGesture(
            GestureDescription.Builder()
                .addStroke(GestureDescription.StrokeDescription(p, 0, 60)).build(),
            null, null
        )
    }

    private fun swipe() {
        val dm = resources.displayMetrics
        val w = dm.widthPixels.toFloat()
        val hh = dm.heightPixels.toFloat()
        val p = Path()
        p.moveTo(w * 0.92f, hh * 0.72f)
        p.lineTo(w * 0.92f, hh * 0.40f)
        dispatchGesture(
            GestureDescription.Builder()
                .addStroke(GestureDescription.StrokeDescription(p, 0, 350)).build(),
            null, null
        )
    }

    private fun findTitle(j: Job, nodes: List<Nd>): Nd? {
        var key = norm(j.q)
        if (key.length > 40) key = key.substring(0, 40)
        if (key.isEmpty()) return null
        return nodes.filter {
            !isOpt(it) && !it.cls.contains("EditText") && it.label.isNotEmpty() &&
                norm(it.label).contains(key)
        }.minByOrNull { it.label.length }
    }

    private fun findOption(region: List<Nd>, a: String): Nd? {
        val k = norm(a)
        if (k.isEmpty()) return null
        val withLabel = region.filter { it.label.isNotEmpty() }
        return withLabel.firstOrNull { isOpt(it) && norm(it.label) == k }
            ?: withLabel.firstOrNull { norm(it.label) == k }
            ?: (if (k.length > 3) withLabel.firstOrNull { isOpt(it) && norm(it.label).startsWith(k) } else null)
    }

    private fun findButton(nodes: List<Nd>, words: List<String>): Nd? =
        nodes.firstOrNull {
            (it.cls.contains("Button") || it.node.isClickable) && norm(it.label) in words
        }

    // ---------- aksi per pertanyaan ----------
    private fun handle(j: Job, region: List<Nd>): Boolean {
        when (j.type) {
            "choice", "checkbox" -> {
                var acted = false
                var allFound = true
                for (a in j.answers) {
                    val o = findOption(region, a)
                    if (o == null) {
                        allFound = false
                        continue
                    }
                    if (a !in j.clicked) {
                        if (!o.node.isChecked) click(o)
                        j.clicked.add(a)
                        acted = true
                    }
                }
                if (allFound) {
                    j.done = true
                    return true
                }
                return acted
            }
            "dropdown" -> {
                val a = j.answers.firstOrNull() ?: ""
                val direct = findOption(region, a)
                if (direct != null && isOpt(direct)) {
                    click(direct)
                    j.done = true
                    return true
                }
                val opener = region.firstOrNull {
                    it.cls.contains("Spinner") || it.cls.contains("ComboBox") ||
                        it.cls.contains("DropDown") || it.cls.contains("ListBox")
                } ?: region.firstOrNull { norm(it.label) in listOf("pilih", "choose") }
                    ?: region.firstOrNull { it.node.isClickable }
                if (opener == null) return false
                click(opener)
                dd = j
                ddTries = 0
                return true
            }
            "text", "paragraph" -> {
                val e = region.firstOrNull { it.cls.contains("EditText") || it.node.isEditable }
                    ?: return false
                e.node.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
                val b = Bundle()
                b.putCharSequence(
                    AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                    j.answers.firstOrNull() ?: ""
                )
                e.node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, b)
                j.done = true
                return true
            }
            else -> {
                j.done = true
                return true
            }
        }
    }

    // ---------- loop utama ----------
    private fun step() {
        steps++
        if (steps > 900) {
            finish("Berhenti: terlalu lama.")
            return
        }
        if (waitTicks > 0) {
            waitTicks--
            return
        }
        val root = targetRoot()
        if (root == null) {
            status("Menunggu browser dengan halaman form di layar...")
            return
        }

        val open = dd
        if (open != null) {
            ddTries++
            val opt = findInAllWindows(open.answers.firstOrNull() ?: "")
            if (opt != null) {
                click(opt)
                open.done = true
                dd = null
            } else if (ddTries > 3) {
                open.done = true
                dd = null
            }
            return
        }

        val nodes = flatten(root)
        val sig = nodes.map { it.label }.filter { it.isNotEmpty() }.take(60).joinToString("|")
        sameSig = if (lastWasSwipe && sig == lastSig) sameSig + 1 else 0
        lastSig = sig
        lastWasSwipe = false

        val total = jobs.size
        status("Menjawab ${jobs.count { it.done }}/$total ...")

        val titles = HashMap<Job, Nd>()
        for (j in jobs) {
            val t = findTitle(j, nodes)
            if (t != null) titles[j] = t
        }
        for (j in jobs) {
            if (j.done) continue
            if (j.q.contains("[baris:")) {
                j.done = true
                continue
            }
            val t = titles[j] ?: continue
            val nextTop = titles.values.map { it.r.top }.filter { it > t.r.top }.minOrNull()
                ?: Int.MAX_VALUE
            val region = nodes.filter { it.r.top > t.r.top && it.r.top < nextTop && it !== t }
            if (handle(j, region)) return
        }

        val pending = jobs.filter { !it.done }
        val atBottom = sameSig >= 2
        if (pending.isEmpty() || atBottom) {
            val btnNext = findButton(
                nodes, listOf("berikutnya", "next", "lanjut", "selanjutnya", "continue")
            )
            val btnSubmit = findButton(nodes, listOf("kirim", "submit"))
            if (pending.isEmpty()) {
                if (btnSubmit != null) {
                    if (autoSubmit) {
                        click(btnSubmit)
                        finish("Selesai ✓ Jawaban dikirim.")
                    } else {
                        finish("Selesai ✓ Semua terjawab. Tekan Kirim sendiri.")
                    }
                    return
                }
                if (btnNext != null) {
                    if (autoNext) {
                        click(btnNext)
                        sameSig = 0
                        lastSig = ""
                        waitTicks = 2
                    } else {
                        finish("Selesai halaman ini. Tekan Berikutnya sendiri.")
                    }
                    return
                }
                if (atBottom) {
                    finish("Selesai. Tombol Kirim tidak ditemukan, cek manual.")
                    return
                }
            } else {
                if (btnNext != null && autoNext) {
                    click(btnNext)
                    sameSig = 0
                    lastSig = ""
                    waitTicks = 2
                    return
                }
                finish("Berhenti: ${pending.size} pertanyaan belum terjawab di akhir halaman. Cek manual.")
                return
            }
        }
        swipe()
        lastWasSwipe = true
    }
}
