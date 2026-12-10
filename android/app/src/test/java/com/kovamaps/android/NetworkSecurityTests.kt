package com.kovamaps.android

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element

/** The manifest and network security config as shipped (read from source, module dir is `app`). */
class NetworkSecurityTests {
    private fun xml(path: String): Element =
        DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }
            .newDocumentBuilder().parse(File(path)).documentElement

    private val androidNs = "http://schemas.android.com/apk/res/android"

    @Test fun theAppRefusesPlainHttpAndUsesTheConfig() {
        val application = xml("src/main/AndroidManifest.xml").getElementsByTagName("application").item(0) as Element
        assertEquals("@xml/network_security_config", application.getAttributeNS(androidNs, "networkSecurityConfig"))
        assertEquals("false", application.getAttributeNS(androidNs, "usesCleartextTraffic"))
    }

    @Test fun releaseTrustsOnlySystemAuthoritiesAndNoHostAllowsCleartext() {
        val config = xml("src/main/res/xml/network_security_config.xml")
        val base = config.getElementsByTagName("base-config").item(0) as Element
        assertEquals("false", base.getAttribute("cleartextTrafficPermitted"))
        val baseSources = (0 until base.getElementsByTagName("certificates").length)
            .map { (base.getElementsByTagName("certificates").item(it) as Element).getAttribute("src") }
        assertEquals(listOf("system"), baseSources)
        assertEquals("no per-domain exception", 0, config.getElementsByTagName("domain-config").length)
        // User CAs only under debug-overrides, which a release build ignores.
        val certificates = config.getElementsByTagName("certificates")
        for (i in 0 until certificates.length) {
            val element = certificates.item(i) as Element
            if (element.getAttribute("src") == "user") {
                assertEquals("debug-overrides", (element.parentNode.parentNode as Element).tagName)
            }
        }
    }

    @Test fun onlyTheEntryPointsThatMustBeExportedAre() {
        val app = xml("src/main/AndroidManifest.xml").getElementsByTagName("application").item(0) as Element
        val exported = mutableListOf<String>()
        for (tag in listOf("activity", "service", "receiver", "provider")) {
            val nodes = app.getElementsByTagName(tag)
            for (i in 0 until nodes.length) {
                val e = nodes.item(i) as Element
                if (e.getAttributeNS(androidNs, "exported") == "true") exported += e.getAttributeNS(androidNs, "name")
            }
        }
        assertEquals(setOf(".MainActivity", ".car.KovaCarAppService", ".widget.FavoritesWidgetReceiver"), exported.toSet())
        val widgetEntry = app.getElementsByTagName("activity").let { nodes ->
            (0 until nodes.length).map { nodes.item(it) as Element }.first { it.getAttributeNS(androidNs, "name") == ".widget.WidgetDirectionsActivity" }
        }
        assertEquals("false", widgetEntry.getAttributeNS(androidNs, "exported"))
        assertFalse(File("src/main/res/xml/backup_rules.xml").readText().contains("domain=\"sharedpref\""))
        assertTrue(File("src/main/res/xml/data_extraction_rules.xml").readText().contains("<include domain=\"file\" path=\"datastore/kova_settings.preferences_pb\" />"))
    }
}
