// WriteLockLookKit, scenario 3: "Sort children" of a large folder holds the content read lock while the alias cache reloads.
// Compiled into a default Umbraco site. It only creates demo DATA at start-up. It adds no runtime behaviour: nothing
// here runs while the demonstration sorts and saves, so the failure comes from stock Umbraco code.
//
//   WriteLockLookKit__DemoSeedPages=N   At start-up, if the site has no demo content yet, create a folder
//                                       "WriteLockLookKit News" with N published child pages (deterministic Bogus text),
//                                       plus a small "WriteLockLookKit Other Site". Default 0.
//   WriteLockLookKit__DemoProperties=P  Properties per page, at least 4 (title, URL alias, summary, body), plus P - 4
//                                       further text fields. Default 32.
//   WriteLockLookKit__DemoOtherPages=M  With seeding, M further published pages in "WriteLockLookKit Other Site", so that
//                                       readers have pages outside the sorted folder. Default 200.
//   WriteLockLookKit__EditorBEmail / __EditorBPassword, WriteLockLookKit__ReaderCEmail / __ReaderCPassword
//                                       With seeding, also create back-office users (Editors group) for editor B and reader C.
//                                       Each session needs its own user: a second sign-in by the same user ends the first.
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
    }
}

/// <summary>Creates the demo content once, deterministically.</summary>
public sealed class WriteLockLookKitDemoSeeder : INotificationAsyncHandler<UmbracoApplicationStartedNotification>
{
    private const int SeedBase = 14195 * 100_003 + 3_000_000;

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
        if (_contentTypeService.Get("wllkArticle") is not null)
        {
            return;
        }

        var pages = int.Parse(_config["WriteLockLookKit:DemoSeedPages"]!);
        var properties = Math.Max(4, int.TryParse(_config["WriteLockLookKit:DemoProperties"], out var p) ? p : 32);
        var started = DateTime.UtcNow;
        Seed(pages, properties);

        await CreateUserAsync("EditorB", "Editor B");
        await CreateUserAsync("ReaderC", "Reader C");
        _logger.LogWarning("WriteLockLookKit: seeded {Pages} pages with {Properties} properties in {Seconds:F0} s", pages, properties, (DateTime.UtcNow - started).TotalSeconds);
    }

    private async Task CreateUserAsync(string key, string name)
    {
        var email = _config[$"WriteLockLookKit:{key}Email"];
        var password = _config[$"WriteLockLookKit:{key}Password"];
        if (string.IsNullOrEmpty(email) || string.IsNullOrEmpty(password))
        {
            return;
        }

        var created = await _userService.CreateAsync(
            Constants.Security.SuperUserKey,
            new UserCreateModel { Email = email, UserName = email, Name = name, UserGroupKeys = new HashSet<Guid> { Constants.Security.EditorGroupKey } },
            approveUser: true);
        if (!created.Success || created.Result.CreatedUser is null)
        {
            _logger.LogError("WriteLockLookKit: could not create {Name} ({Status})", name, created.Status);
            return;
        }

        var changed = await _userService.ChangePasswordAsync(Constants.Security.SuperUserKey, new ChangeUserPasswordModel { UserKey = created.Result.CreatedUser.Key, NewPassword = password });
        _logger.LogWarning("WriteLockLookKit: {Name} created (password set: {Success})", name, changed.Success);
    }

    private void Seed(int pages, int properties)
    {
        ContentType folder = NewType("wllkFolder", "WriteLockLookKit Folder");
        ContentType article = NewType("wllkArticle", "WriteLockLookKit Article");
        AddProperty(article, "umbracoUrlAlias", "URL alias", Constants.DataTypes.Textbox, Constants.PropertyEditors.Aliases.TextBox, ValueStorageType.Nvarchar);
        AddProperty(article, "summary", "Summary", Constants.DataTypes.Textarea, Constants.PropertyEditors.Aliases.TextArea, ValueStorageType.Ntext);
        AddProperty(article, "body", "Body", Constants.DataTypes.RichtextEditor, Constants.PropertyEditors.Aliases.RichText, ValueStorageType.Ntext);
        var extra = properties - 4;
        for (var i = 1; i <= extra; i++)
        {
            if (i % 2 == 1)
            {
                AddProperty(article, $"field{i:D2}", $"Field {i:D2}", Constants.DataTypes.Textbox, Constants.PropertyEditors.Aliases.TextBox, ValueStorageType.Nvarchar);
            }
            else
            {
                AddProperty(article, $"field{i:D2}", $"Field {i:D2}", Constants.DataTypes.Textarea, Constants.PropertyEditors.Aliases.TextArea, ValueStorageType.Ntext);
            }
        }

        _contentTypeService.Save(article);
        folder.AllowedAsRoot = true;
        folder.AllowedContentTypes = new[] { new ContentTypeSort(folder.Key, 0, folder.Alias), new ContentTypeSort(article.Key, 1, article.Alias) };
        _contentTypeService.Save(folder);

        // A second, small site for "another editor's" page, outside the news folder.
        IContent other = new Content("WriteLockLookKit Other Site", Constants.System.Root, folder);
        IContent otherPage = new Content("Another editor's page", -1, article);
        IContent news = new Content("WriteLockLookKit News", Constants.System.Root, folder);
        using (ICoreScope scope = _scopeProvider.CreateCoreScope())
        {
            using (scope.Notifications.Suppress())
            {
                _contentService.Save(other);
                otherPage.ParentId = other.Id;
                _contentService.Save(otherPage);
                _contentService.Save(news);
            }

            scope.Complete();
        }

        // Pages in the other site, outside the folder that is sorted (the readers' "outside the branch" pages).
        var otherPages = int.TryParse(_config["WriteLockLookKit:DemoOtherPages"], out var op) ? op : 200;
        using (ICoreScope scope = _scopeProvider.CreateCoreScope())
        {
            using (scope.Notifications.Suppress())
            {
                _contentService.Save(Enumerable.Range(0, otherPages).Select(i => NewArticle(other.Id, article, 900_000 + i, extra)).ToList());
            }

            scope.Complete();
        }

        // All N articles are direct children of the news folder, as in a news or blog archive.
        for (var index = 0; index < pages;)
        {
            var batch = new List<IContent>();
            using ICoreScope scope = _scopeProvider.CreateCoreScope();
            using (scope.Notifications.Suppress())
            {
                for (var b = 0; b < 100 && index < pages; b++, index++)
                {
                    batch.Add(NewArticle(news.Id, article, index, extra));
                }

                _contentService.Save(batch);
            }

            scope.Complete();
        }

        foreach (IContent root in new[] { news, other })
        {
            _contentService.PublishBranch(_contentService.GetById(root.Id)!, PublishBranchFilter.IncludeUnpublished, new[] { "*" });
        }
    }

    private static IContent NewArticle(int parentId, IContentType type, int index, int extra)
    {
        var faker = new Faker { Random = new Randomizer(SeedBase + index) };
        var c = new Content($"{faker.Lorem.Sentence(3).TrimEnd('.')} {index:D5}", parentId, type);
        c.SetValue("title", faker.Lorem.Sentence(faker.Random.Int(4, 8)));
        c.SetValue("summary", faker.Lorem.Paragraph(3));
        c.SetValue("body", $"<p>{string.Join("</p><p>", faker.Lorem.Paragraphs(faker.Random.Int(3, 8), "|").Split('|'))}</p>");
        if (index % 10 == 0)
        {
            // One page in ten has URL aliases, as some sites use for old or campaign URLs.
            c.SetValue("umbracoUrlAlias", string.Join(",", Enumerable.Range(0, faker.Random.Int(1, 3)).Select(i => $"{faker.Lorem.Slug(3)}-{index:D5}-{i}")));
        }

        for (var i = 1; i <= extra; i++)
        {
            c.SetValue($"field{i:D2}", i % 2 == 1 ? faker.Lorem.Sentence(faker.Random.Int(4, 10)) : faker.Lorem.Paragraph(2));
        }

        return c;
    }

    private ContentType NewType(string alias, string name)
    {
        var type = new ContentType(_shortStringHelper, -1) { Alias = alias, Name = name, Icon = "icon-document" };
        type.AddPropertyGroup("content", "Content");
        AddProperty(type, "title", "Title", Constants.DataTypes.Textbox, Constants.PropertyEditors.Aliases.TextBox, ValueStorageType.Nvarchar);
        _contentTypeService.Save(type);
        return type;
    }

    private void AddProperty(ContentType type, string alias, string name, int dataTypeId, string editorAlias, ValueStorageType storage) =>
        type.AddPropertyType(new PropertyType(_shortStringHelper, editorAlias, storage, alias) { Name = name, DataTypeId = dataTypeId }, "content");
}
