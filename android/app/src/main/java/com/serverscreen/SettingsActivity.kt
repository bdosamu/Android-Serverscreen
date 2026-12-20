package com.serverscreen

import android.app.Activity
import android.content.SharedPreferences
import android.os.Bundle
import android.preference.PreferenceManager
import android.widget.ArrayAdapter
import android.widget.Button
import android.widget.EditText
import android.widget.Spinner
import android.widget.Switch

class SettingsActivity : Activity() {

    private lateinit var prefs: SharedPreferences
    private lateinit var fontSizeEdit: EditText
    private lateinit var themeSpinner: Spinner
    private lateinit var vibrationSwitch: Switch
    private lateinit var bgSwitch: Switch

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_settings)

        prefs = PreferenceManager.getDefaultSharedPreferences(this)

        fontSizeEdit = findViewById(R.id.fontSizeEdit)
        themeSpinner = findViewById(R.id.themeSpinner)
        vibrationSwitch = findViewById(R.id.vibrationSwitch)
        bgSwitch = findViewById(R.id.bgSwitch)
        val saveButton = findViewById<Button>(R.id.saveButton)

        // Populate current values
        fontSizeEdit.setText(prefs.getString("font_size", "14"))
        vibrationSwitch.isChecked = prefs.getBoolean("vibration", false)
        bgSwitch.isChecked = prefs.getBoolean("show_backgrounds", false)

        // Theme spinner
        val themes = arrayOf("green", "amber", "white")
        val adapter = ArrayAdapter(this, android.R.layout.simple_spinner_item, themes)
        adapter.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item)
        themeSpinner.adapter = adapter
        val currentTheme = prefs.getString("theme", "green") ?: "green"
        themeSpinner.setSelection(themes.indexOf(currentTheme))

        saveButton.setOnClickListener {
            val editor = prefs.edit()
            editor.putString("font_size", fontSizeEdit.text.toString())
            editor.putString("theme", themes[themeSpinner.selectedItemPosition])
            editor.putBoolean("vibration", vibrationSwitch.isChecked)
            editor.putBoolean("show_backgrounds", bgSwitch.isChecked)
            editor.apply()

            // Notify main activity to apply settings
            setResult(RESULT_OK)
            finish()
        }
    }
}