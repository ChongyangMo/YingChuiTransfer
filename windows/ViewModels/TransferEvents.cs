using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using QuickTransfer.Models;

namespace QuickTransfer.ViewModels;

public sealed partial class MainViewModel
{
    private readonly Dictionary<string, TransferRecord> rows = new();

    private void HandleBatch(IReadOnlyList<JsonElement> events)
    {
        foreach (var value in events)
        {
            try { Handle(value); }
            catch (Exception error) { Report(error); }
        }
    }

    private void Handle(JsonElement value)
    {
        var type = String(value, "type");
        var id = String(value, "id");
        rows.TryGetValue(id, out var record);
        switch (type)
        {
            case "ready":
                ready = true;
                Status = "";
                UpdateCommands();
                var readyPort = (int)Number(value, "port");
                activePort = readyPort > 0 ? readyPort : Settings.Port;
                Ready?.Invoke(activePort);
                TriggerLanScan(activePort);
                break;
            case "devices":
                ReconcileDevices(value.GetProperty("devices"));
                break;
            case "offline":
                lastLivePeerIds.Remove(id);
                var offline = Devices.FirstOrDefault(peer => peer.Id == id);
                if (offline != null) Devices.Remove(offline);
                if (SelectedDevice?.Id == id)
                {
                    suppressPeerSave = true;
                    try { SelectedDevice = null; }
                    finally { suppressPeerSave = false; }
                    SelectPreferredDevice();
                }
                break;
            case "incoming": Incoming?.Invoke(value); break;
            case "dismiss": DismissIncoming?.Invoke(id); break;
            case "transfer":
                var batchId = String(value, "session", id);
                var row = new TransferRecord(id, String(value, "name"), Number(value, "size"))
                {
                    State = String(value, "direction") == "send" ? "正在发送" : "正在接收",
                    BatchId = batchId,
                    StartedAt = Records.FirstOrDefault(item => item.BatchId == batchId)?.StartedAt ?? DateTimeOffset.Now
                };
                AddRecord(row);
                if (value.TryGetProperty("paths", out var paths) && paths.ValueKind == JsonValueKind.Array)
                    _ = LoadRecordFilesAsync(row, paths.EnumerateArray().Select(path => path.GetString()!).ToArray());
                break;
            case "progress":
                if (record is { Active: true }) record.Progress = record.Size > 0 ? Math.Clamp(Number(value, "bytes") / record.Size * 100, 0, 100) : 0;
                break;
            case "sent":
            case "received":
                var wasActiveSend = id == activeSendId;
                if (wasActiveSend)
                {
                    sending = false;
                    if (Text == sentText && Attachments.Select(file => file.Path).SequenceEqual(sentFiles))
                    { Text = ""; Attachments.Clear(); }
                    UpdateCommands();
                }
                if (type == "sent")
                {
                    Status = "";
                    var peerAlias = wasActiveSend && sentPeerAlias.Length > 0 ? sentPeerAlias : SelectedDevice?.Alias ?? "";
                    ShowToast(peerAlias.Length > 0 ? $"已发送至 {peerAlias}" : "已发送", true);
                }
                if (record != null)
                {
                    record.Progress = 100;
                    if (type == "received")
                    {
                        _ = CompleteReceiveAsync(record, String(value, "path"), Settings.HeicReceiveFormat);
                        break;
                    }
                    record.Active = false;
                    ActiveTransfers.Remove(record);
                    record.State = "已发送";
                    PublishFiles(record);
                }
                break;
            case "text":
                TextReceived?.Invoke(String(value, "alias"), String(value, "text"));
                break;
            case "failed":
            case "error":
            case "cancelled":
                if (id == activeSendId || (type == "error" && id.Length == 0 && sending && !rows.ContainsKey(activeSendId)))
                { sending = false; UpdateCommands(); }
                var failureMessage = String(value, "message", "传输已取消");
                ShowToast(failureMessage, false);
                if (!ready) Status = failureMessage;
                if (record != null) { record.Active = false; ActiveTransfers.Remove(record); record.State = type == "cancelled" ? "已取消" : "传输失败"; }
                break;
        }
#if DEBUG
        VerifyEvent(value);
#endif
    }

    private void ReconcileDevices(JsonElement peers)
    {
        var ids = new HashSet<string>(StringComparer.Ordinal);
        var liveSnapshot = new List<Services.CachedPeer>();
        foreach (var value in peers.EnumerateArray())
        {
            var id = String(value, "id");
            ids.Add(id);
            var peer = Devices.FirstOrDefault(item => item.Id == id);
            if (peer == null) { peer = new Peer(id); Devices.Add(peer); }
            peer.Alias = String(value, "alias");
            peer.Mobile = value.TryGetProperty("mobile", out var mobile) && mobile.ValueKind == JsonValueKind.True;
            liveSnapshot.Add(new Services.CachedPeer(peer.Id, peer.Alias, peer.Mobile));
        }
        lastLivePeerIds.Clear();
        foreach (var id in ids) lastLivePeerIds.Add(id);
        if (DateTimeOffset.UtcNow >= reconnectGraceUntil)
        {
            foreach (var peer in Devices.Where(peer => !ids.Contains(peer.Id)).ToArray()) Devices.Remove(peer);
            if (SelectedDevice != null && !Devices.Contains(SelectedDevice))
            {
                suppressPeerSave = true;
                try { SelectedDevice = null; }
                finally { suppressPeerSave = false; }
            }
        }
        SelectPreferredDevice();
        if (liveSnapshot.Count > 0)
            _ = Task.Run(() => Settings.SaveRecentPeers(liveSnapshot));
        SendCommand.Refresh();
    }

    private void AddRecord(TransferRecord record)
    {
        if (rows.TryGetValue(record.Id, out var previous)) Records.Remove(previous);
        rows[record.Id] = record;
        Records.Insert(0, record);
        if (record.Active) ActiveTransfers.Add(record);
        while (Records.Count > 30)
        {
            var last = Records.LastOrDefault(item => !item.Active && !item.Files.Any(file => file.IsPinned));
            if (last == null) break;
            Records.Remove(last);
            rows.Remove(last.Id);
            foreach (var item in Gallery.Where(item => item.Record == last).ToArray()) Gallery.Remove(item);
        }
        RebuildGalleryTimeline();
    }

    private async Task LoadRecordFilesAsync(TransferRecord record, string[] paths)
    {
        try
        {
            foreach (var file in await FileService.ReadFilesAsync(paths))
            {
                file.IsPinned = IsPinnedPath(file.Path);
                record.Files.Add(file);
            }
            record.FilesChanged();
            if (!record.Active && (record.State is "已发送" or "已接收") && Records.Contains(record)) PublishFiles(record);
        }
        catch (Exception error) { Report(error); }
    }

    private void PublishFiles(TransferRecord record, bool newest = true)
    {
        var additions = record.Files.Where(file => !Gallery.Any(item => item.Record == record && item.File.Path == file.Path)).ToArray();
        foreach (var file in newest ? additions.Reverse() : additions)
        {
            var item = new GalleryItem(record, file);
            if (newest) Gallery.Insert(0, item);
            else Gallery.Add(item);
        }
        RebuildGalleryTimeline();
    }

    internal static string String(JsonElement value, string name, string fallback = "") =>
        value.TryGetProperty(name, out var property) && property.ValueKind == JsonValueKind.String ? property.GetString()! : fallback;
    private static double Number(JsonElement value, string name) =>
        value.TryGetProperty(name, out var property) && property.ValueKind == JsonValueKind.Number && property.TryGetDouble(out var number) ? number : 0;
}
