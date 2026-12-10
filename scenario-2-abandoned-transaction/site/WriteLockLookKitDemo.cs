// WriteLockLookKit, scenario 2: an abandoned transaction after out-of-order scope disposal.
// Compiled into a default Umbraco site. Everything is off unless an environment variable enables it, so the same image
// is also the control.
//
//   WriteLockLookKit__DemoSeedPages=N   At start-up, if the site has no demo content yet, create "WriteLockLookKit Demo
//                                       Site" with N published pages (deterministic Bogus text), plus a small
//                                       "WriteLockLookKit Other Site". Default 0.
//   WriteLockLookKit__EditorBEmail / __EditorBPassword
//                                       With seeding, also create a second back-office user (Editors group), so that two
//                                       editors can work at once without ending each other's sessions.
//   WriteLockLookKit__ForkHandler=on    Register a package-style ContentSavingNotification handler, for pages under
//                                       "WriteLockLookKit Demo Site" only, so that saves elsewhere stay ordinary. It starts
//                                       background work that opens a scope WITHOUT suppressing execution-context flow, and
//                                       waits until that work has opened its scope before returning. The work's scope then
//                                       sits on top of the save's ambient scope when the save's scope is disposed, so
//                                       Scope.Dispose throws "not the Ambient Scope" before it ends the save's transaction,
//                                       and the session keeps its lock on umbracoLock -333.
//                                       The wait makes the race deterministic for the demonstration. Without it, the leak
//                                       happens in roughly 40-85 % of saves, depending on timing. Default off.
//
// This is demonstration code for a bug report, NOT a recommended pattern. A real handler must suppress flow
// (ExecutionContext.SuppressFlow) around background work, or do it in a "-ed" handler (Saved, Published).
using Bogus;
using Umbraco.Cms.Core;
using Umbraco.Cms.Core.Composing;
using Umbraco.Cms.Core.DependencyInjection;
using Umbraco.Cms.Core.Events;
using Umbraco.Cms.Core.Models;
using Umbraco.Cms.Core.Models.Membership;
using Umbraco.Cms.Core.Notifications;
using Umbraco.Cms.Core.Scoping;
using Umbraco.Cms.Core.Services;
using Umbraco.Cms.Core.Strings;

namespace Demo;

public sealed class WriteLockLookKitDemoComposer : IComposer
{
    public void Compose(IUmbracoBuilder builder)
    {
        if (int.TryParse(builder.Config["WriteLockLookKit:DemoSeedPages"], out var pages) && pages > 0)
        {
            builder.AddNotificationAsyncHandler<UmbracoApplicationStartedNotification, WriteLockLookKitDemoSeeder>();
        }

        if (string.Equals(builder.Config["WriteLockLookKit:ForkHandler"], "on", StringComparison.OrdinalIgnoreCase))
        {
            builder.AddNotificationAsyncHandler<ContentSavingNotification, WriteLockLookKitForkingSavingHandler>();
        }
    }
}

/// <summary>Set while the demo content is being created, so the fork handler leaves the seeding alone.</summary>
public static class WriteLockLookKitDemoState
{
    public static volatile bool Seeding;
}

/// <summary>The package-style handler: background work that inherits the save's execution context.</summary>
public sealed class WriteLockLookKitForkingSavingHandler : INotificationAsyncHandler<ContentSavingNotification>
{
    private readonly ICoreScopeProvider _scopeProvider;
    private readonly IContentService _contentService;
    private readonly ILogger<WriteLockLookKitForkingSavingHandler> _logger;

    public WriteLockLookKitForkingSavingHandler(ICoreScopeProvider scopeProvider, IContentService contentService, ILogger<WriteLockLookKitForkingSavingHandler> logger)
    {
        _scopeProvider = scopeProvider;
        _contentService = contentService;
        _logger = logger;
    }

    public async Task HandleAsync(ContentSavingNotification notification, CancellationToken cancellationToken)
    {
        if (WriteLockLookKitDemoState.Seeding)
        {
            return;
        }

        // Only pages under "WriteLockLookKit Demo Site": the (pretend) package's work is about that site's content.
        IContent? site = _contentService.GetRootContent().FirstOrDefault(c => c.Name == "WriteLockLookKit Demo Site");
        if (site is null || !notification.SavedEntities.Any(e => e.Path.StartsWith($"-1,{site.Id},", StringComparison.Ordinal)))
        {
            return;
        }

        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        // Task.Run flows the execution context, and with it the save's (non-empty) ambient scope stack.
        _ = Task.Run(async () =>
        {
            using ICoreScope scope = _scopeProvider.CreateCoreScope();
            started.TrySetResult();
            await Task.Delay(TimeSpan.FromSeconds(3));
            scope.Complete();
        });

        await started.Task;
        _logger.LogWarning("WriteLockLookKit: forked background work for {Count} item(s) without suppressing flow", notification.SavedEntities.Count());
    }
}

/// <summary>Creates the demo content once, deterministically.</summary>
public sealed class WriteLockLookKitDemoSeeder : INotificationAsyncHandler<UmbracoApplicationStartedNotification>
{
    private readonly IContentTypeService _contentTypeService;
    private readonly IContentService _contentService;
    private readonly ICoreScopeProvider _scopeProvider;
    private readonly IShortStringHelper _shortStringHelper;
    private readonly IUserService _userService;
    private readonly IConfiguration _config;
    private readonly ILogger<WriteLockLookKitDemoSeeder> _logger;

    public WriteLockLookKitDemoSeeder(IContentTypeService contentTypeService, IContentService contentService, ICoreScopeProvider scopeProvider,
        IShortStringHelper shortStringHelper, IUserService userService, IConfiguration config, ILogger<WriteLockLookKitDemoSeeder> logger)
    {
        _contentTypeService = contentTypeService;
        _contentService = contentService;
        _scopeProvider = scopeProvider;
        _shortStringHelper = shortStringHelper;
        _userService = userService;
        _config = config;
        _logger = logger;
    }

    public async Task HandleAsync(UmbracoApplicationStartedNotification notification, CancellationToken cancellationToken)
    {
        if (_contentTypeService.Get("wllkPage") is not null)
        {
            return;
        }

        var pages = int.Parse(_config["WriteLockLookKit:DemoSeedPages"]!);
        var started = DateTime.UtcNow;
        WriteLockLookKitDemoState.Seeding = true;
        try
        {
            Seed(pages);
        }
        finally
        {
            WriteLockLookKitDemoState.Seeding = false;
        }

        await CreateEditorBAsync();
        _logger.LogWarning("WriteLockLookKit: seeded {Pages} pages in {Seconds:F0} s", pages, (DateTime.UtcNow - started).TotalSeconds);
    }

    private async Task CreateEditorBAsync()
    {
        var email = _config["WriteLockLookKit:EditorBEmail"];
        var password = _config["WriteLockLookKit:EditorBPassword"];
        if (string.IsNullOrEmpty(email) || string.IsNullOrEmpty(password))
        {
            return;
        }

        var created = await _userService.CreateAsync(
            Constants.Security.SuperUserKey,
            new UserCreateModel { Email = email, UserName = email, Name = "Editor B", UserGroupKeys = new HashSet<Guid> { Constants.Security.EditorGroupKey } },
            approveUser: true);
        if (!created.Success || created.Result.CreatedUser is null)
        {
            _logger.LogError("WriteLockLookKit: could not create editor B ({Status})", created.Status);
            return;
        }

        var changed = await _userService.ChangePasswordAsync(Constants.Security.SuperUserKey, new ChangeUserPasswordModel { UserKey = created.Result.CreatedUser.Key, NewPassword = password });
        _logger.LogWarning("WriteLockLookKit: editor B created (password set: {Success})", changed.Success);
    }

    private void Seed(int pages)
    {
        ContentType folder = NewType("wllkFolder", "WriteLockLookKit Folder");
        ContentType page = NewType("wllkPage", "WriteLockLookKit Page");
        AddText(page, "summary", "Summary", Constants.DataTypes.Textarea, Constants.PropertyEditors.Aliases.TextArea, ValueStorageType.Ntext);
        AddText(page, "body", "Body", Constants.DataTypes.RichtextEditor, Constants.PropertyEditors.Aliases.RichText, ValueStorageType.Ntext);
        _contentTypeService.Save(page);
        folder.AllowedAsRoot = true;
        folder.AllowedContentTypes = new[] { new ContentTypeSort(folder.Key, 0, folder.Alias), new ContentTypeSort(page.Key, 1, page.Alias) };
        _contentTypeService.Save(folder);
        page.AllowedContentTypes = new[] { new ContentTypeSort(page.Key, 0, page.Alias) };
        _contentTypeService.Save(page);

        // A second, small site for "another editor's" page, outside the demo site.
        IContent other = new Content("WriteLockLookKit Other Site", Constants.System.Root, folder);
        IContent otherPage = new Content("Another editor's page", -1, page);
        IContent site = new Content("WriteLockLookKit Demo Site", Constants.System.Root, folder);
        using (ICoreScope scope = _scopeProvider.CreateCoreScope())
        {
            using (scope.Notifications.Suppress())
            {
                _contentService.Save(other);
                otherPage.ParentId = other.Id;
                _contentService.Save(otherPage);
                _contentService.Save(site);
            }

            scope.Complete();
        }

        var sections = Math.Max(1, pages / 100);
        var index = 0;
        for (var s = 0; s < sections && index < pages; s++)
        {
            IContent section = new Content($"Section {s + 1}", site.Id, folder);
            var batch = new List<IContent>();
            using ICoreScope scope = _scopeProvider.CreateCoreScope();
            using (scope.Notifications.Suppress())
            {
                _contentService.Save(section);
                for (var p = 0; p < 100 && index < pages; p++, index++)
                {
                    var faker = new Faker { Random = new Randomizer(14195 * 100_003 + index) };
                    var c = new Content($"{faker.Lorem.Sentence(3).TrimEnd('.')} {index:D5}", section.Id, page);
                    c.SetValue("summary", faker.Lorem.Paragraph(3));
                    c.SetValue("body", $"<p>{string.Join("</p><p>", faker.Lorem.Paragraphs(faker.Random.Int(3, 8), "|").Split('|'))}</p>");
                    batch.Add(c);
                }

                _contentService.Save(batch);
            }

            scope.Complete();
        }

        foreach (IContent root in new[] { site, other })
        {
            _contentService.PublishBranch(_contentService.GetById(root.Id)!, PublishBranchFilter.IncludeUnpublished, new[] { "*" });
        }
    }

    private ContentType NewType(string alias, string name)
    {
        var type = new ContentType(_shortStringHelper, -1) { Alias = alias, Name = name, Icon = "icon-document" };
        type.AddPropertyGroup("content", "Content");
        AddText(type, "title", "Title", Constants.DataTypes.Textbox, Constants.PropertyEditors.Aliases.TextBox, ValueStorageType.Nvarchar);
        _contentTypeService.Save(type);
        return type;
    }

    private void AddText(ContentType type, string alias, string name, int dataTypeId, string editorAlias, ValueStorageType storage) =>
        type.AddPropertyType(new PropertyType(_shortStringHelper, editorAlias, storage, alias) { Name = name, DataTypeId = dataTypeId }, "content");
}
