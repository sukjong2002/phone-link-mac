package dev.seokjong.phonelink.acceptance;

import android.app.Activity;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.RemoteInput;
import android.content.Intent;
import android.os.Bundle;

public final class FixtureActivity extends Activity {
    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        NotificationManager manager = getSystemService(NotificationManager.class);
        manager.createNotificationChannel(new NotificationChannel("fixture", "Acceptance", NotificationManager.IMPORTANCE_DEFAULT));
        PendingIntent reply = PendingIntent.getBroadcast(this, 1, new Intent(this, ReplyReceiver.class),
                PendingIntent.FLAG_MUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        Notification.Action action = new Notification.Action.Builder(
                android.R.drawable.ic_menu_send, "Reply", reply)
                .addRemoteInput(new RemoteInput.Builder("reply").setLabel("Acceptance reply").build())
                .setSemanticAction(Notification.Action.SEMANTIC_ACTION_REPLY)
                .build();
        manager.notify("PL-ACCEPTANCE-REPLY", 7, new Notification.Builder(this, "fixture")
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle("PhoneLinkMac reply fixture")
                .setContentText("Local acceptance notification")
                .setCategory(Notification.CATEGORY_MESSAGE)
                .addAction(action)
                .build());
        finish();
    }
}
