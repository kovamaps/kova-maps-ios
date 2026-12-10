package com.kovamaps.android.widget

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Binder
import android.os.Bundle
import com.kovamaps.android.MainActivity

/** Glance's activity PendingIntent can open this private entry point from the launcher. */
class WidgetDirectionsActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        intent.data?.let { destination ->
            val proof = Bundle().apply { putBinder(PROOF, widgetTap) }
            startActivity(Intent(this, MainActivity::class.java).setData(destination).putExtras(proof))
        }
        finish()
    }

    companion object {
        private val widgetTap = Binder()
        private const val PROOF = "com.kovamaps.android.widget.directions"

        fun intent(context: Context, id: String, owner: String?): Intent {
            val data = Uri.Builder().scheme("kova").authority("widget-directions").appendQueryParameter("id", id)
            owner?.let { data.appendQueryParameter("owner", it) }
            return Intent(context, WidgetDirectionsActivity::class.java).setData(data.build())
        }

        /** A caller of the exported main activity cannot supply this process's binder. */
        fun isForwarded(intent: Intent): Boolean =
            intent.data?.host == "widget-directions" &&
                runCatching { intent.extras?.getBinder(PROOF) === widgetTap }.getOrDefault(false)
    }
}
