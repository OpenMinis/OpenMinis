package com.openminis.app.notification

import android.content.Context
import android.content.ContextWrapper
import android.content.res.Resources

/** Unit tests build without app resources, and these paths only need some text. */
@Suppress("DEPRECATION")
internal class StringlessContext(base: Context) : ContextWrapper(base) {
    private val strings = object : Resources(base.resources.assets, base.resources.displayMetrics, base.resources.configuration) {
        override fun getString(id: Int): String = "text"
        override fun getString(id: Int, vararg formatArgs: Any?): String = "text"
    }

    override fun getResources(): Resources = strings
    override fun getApplicationContext(): Context = this
}
