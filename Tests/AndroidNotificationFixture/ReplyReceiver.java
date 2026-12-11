package dev.seokjong.phonelink.acceptance;

import android.app.RemoteInput;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;
import android.util.Log;

public final class ReplyReceiver extends BroadcastReceiver {
    @Override public void onReceive(Context context, Intent intent) {
        Bundle results = RemoteInput.getResultsFromIntent(intent);
        CharSequence reply = results == null ? null : results.getCharSequence("reply");
        Log.i("PLAcceptanceFixture", "Local inline reply matches fixture: " + "PL-REPLY-CHECK".contentEquals(reply == null ? "" : reply));
    }
}
