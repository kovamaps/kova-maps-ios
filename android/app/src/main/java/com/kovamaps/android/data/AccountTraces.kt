package com.kovamaps.android.data

import android.content.Context
import com.kovamaps.android.data.navigation.SavedTrip
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.data.sync.SyncCoordinator

/** What one account leaves on the phone, removed when it is signed out or deleted here. */
object AccountTraces {
    fun install(sync: SyncCoordinator, context: Context, places: PlacesService, forgetReports: suspend (String) -> Unit) {
        sync.onAccountRemoved { account ->
            forgetReports(account.id)
            // Where the account went and what it looked at leave with it.
            places.forgetDisk()
            context.getSharedPreferences(SavedTrip.PREFS, Context.MODE_PRIVATE).edit().clear().commit()
        }
    }
}
