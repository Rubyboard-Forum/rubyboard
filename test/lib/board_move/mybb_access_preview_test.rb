require "test_helper"

class MybbAccessPreviewTest < ActiveSupport::TestCase
  KEYS = %i[view read create_topic reply edit].freeze
  ALLOW = { "canview"=>1, "canviewthreads"=>1, "canpostthreads"=>1, "canpostreplys"=>1, "caneditposts"=>1,
    "modthreads"=>0, "modposts"=>0, "mod_edit_posts"=>0 }.freeze
  DEFAULT = { "isbannedgroup"=>0, "cancp"=>0, "canmodcp"=>0, "issupermod"=>0,
    "canviewboardclosed"=>0, "maxposts"=>0, "edittimelimit"=>0 }.merge(ALLOW).freeze

  setup do
    @rows = [group(1, "canpostthreads"=>0,"canpostreplys"=>0,"caneditposts"=>0),group(2),group(3),
      *membership(11,2), *membership(12,2,[3]), forum(21,0,"21",type:"c",open:0), forum(22,21,"21,22"),
      forum(23,22,"21,22,23"), setting("boardclosed",0), setting("forcelogin",0), setting("emailkeep",0)]
    @permission_id=0
  end

  test "stock guest and registered group defaults distinguish read and ordinary posting rights" do
    assert_equal [true,true,false,false,false], values(rights(nil))
    assert_equal [true,true,true,true,true], values(rights(11))
    assert_equal [true,true,true,true,true], values(rights(12))
    assert_empty rights(11)[:notes]
  end

  test "nearest inherited per-group rule replaces its group defaults; additional groups can grant rights" do
    permission(21,2,"canview"=>0,"canviewthreads"=>0,"canpostthreads"=>0,"canpostreplys"=>0,"caneditposts"=>0)
    assert_equal [false,false,false,false,false], values(rights(11))
    assert_equal [true,true,true,true,true], values(rights(12))
    permission(22,2,"canview"=>1,"canviewthreads"=>1,"canpostthreads"=>0,"canpostreplys"=>1,"caneditposts"=>1)
    assert_equal [true,true,false,true,true], values(rights(11))
    assert_equal [true,true,false,true,true], values(rights(11,23))
    permission(23,3,"canpostthreads"=>0,"canpostreplys"=>0,"caneditposts"=>0)
    assert_equal [true,true,false,true,true], values(rights(12,23))
  end

  test "own-thread view and reply restrictions remain conditional and another granting group clears them" do
    permission(22,2,"canonlyviewownthreads"=>1,"canonlyreplyownthreads"=>1)
    assert_equal [true,nil,true,nil,true], values(rights(11))
    assert_includes rights(11)[:notes], :own_threads
    assert_equal [true,true,true,true,true], values(rights(12))
    permission(23,2,"canonlyviewownthreads"=>0,"canonlyreplyownthreads"=>1)
    assert_equal [true,true,true,nil,true], values(rights(11,23))
  end

  test "global permission deny and login/closed board gates override forum allowance" do
    group_data(2)["canview"]=0
    permission(22,2)
    assert_equal [false]*5, values(rights(11))
    assert_equal [true]*5, values(rights(12))
    setting_value("forcelogin",1)
    assert_equal [false]*5, values(rights(nil))
    assert_includes rights(nil)[:notes], :force_login
    setting_value("boardclosed",1)
    assert_equal [false]*5, values(rights(12))
    assert_includes rights(12)[:notes], :board_closed
    group_data(3)["canviewboardclosed"]=1
    assert_equal [true]*5, values(rights(12))
  end

  test "inactive ancestors, closed forums, categories, redirects and password gates" do
    assert_equal [true,false,false,false,false], values(rights(11,21))
    assert_includes rights(11,21)[:notes], :forum_category
    # Category open=0 does not close its child on stock MyBB.
    assert_equal [true]*5, values(rights(11,22))
    forum_data(22)["open"]=0
    assert_equal [true,true,false,false,false], values(rights(11,22))
    assert_includes rights(11,22)[:notes], :forum_closed
    assert_equal [true]*5, values(rights(11,23))
    forum_data(21)["password_required"]=1
    assert_equal [nil,nil,false,false,false], values(rights(11,22))
    assert_includes rights(11,22)[:notes], :forum_password
    forum_data(21)["active"]=0
    assert_equal [false]*5, values(rights(11,23))
    assert_includes rights(11,23)[:notes], :forum_inactive
    forum_data(21)["active"]=1
    forum_data(21)["password_required"]=0
    forum_data(23)["is_redirect"]=1
    assert_equal [false]*5, values(rights(11,23))
    assert_includes rights(11,23)[:notes], :redirect
  end

  test "ordinary create and edit follow separate stock gates from thread reading" do
    permission(22,2,"canviewthreads"=>0)
    assert_equal [true,false,true,false,true], values(rights(11))
    permission(23,2,"canview"=>0,"canviewthreads"=>0)
    assert_equal [false,false,false,false,true], values(rights(11,23))
  end

  test "posting suspension, moderation and numeric group limits" do
    user_data(11)["suspendposting"]=1
    assert_equal [true,true,false,false,false], values(rights(11))
    assert_includes rights(11)[:notes], :posting_suspended
    user_data(11)["suspendposting"]=0
    user_data(11)["moderateposts"]=1
    assert_equal [true]*5, values(rights(11))
    assert_includes rights(11)[:notes], :moderated_posting
    group_data(2)["maxposts"]=8
    group_data(2)["edittimelimit"]=30
    assert_equal [true,true,nil,nil,nil], values(rights(11))
    assert_includes rights(11)[:notes], :posting_limit
    assert_includes rights(11)[:notes], :edit_time_limit
    assert_equal [true]*5, values(rights(12)) # group 3 grants unlimited
  end

  test "staff has distinct contextual edit powers; ancestor user/group moderators are recognized" do
    @rows << moderator(21,11,0)
    assert_equal [true,true,true,true,nil], values(rights(11))
    assert_includes rights(11)[:notes], :staff
    assert_equal [true]*5, values(rights(12))
    @rows << moderator(21,3,1)
    assert_equal [true,true,true,true,nil], values(rights(12,23))
    group_data(3)["issupermod"]=1
    assert_includes rights(12)[:notes], :staff
    @rows.select { |row| row["table"]=="moderators" }.each { |row| row["data"]["fid"]=999 }
    assert_nil rights(11)[:edit]
    assert_includes rights(11)[:notes], :invalid_evidence
  end

  test "banned membership and direct restrictions never assume a blanket permission replay" do
    @rows << access_ban("banned",11,{"uid"=>11,"gid"=>7,"dateline"=>500,"lifted"=>600},false)
    assert_equal [nil]*5, values(rights(11))
    assert_includes rights(11)[:notes], :ban
    assert_equal [true]*5, values(rights(12))
    group_data(3)["isbannedgroup"]=1
    assert_equal [nil]*5, values(rights(12))
    assert_includes rights(12)[:notes], :ban
  end

  test "IP and email filters remain unresolved without evaluating addresses; username filter does not restrict current members" do
    @rows << access_ban("banfilters",0,{"fid"=>1,"type"=>2,"filter"=>"synthetic"},false)
    assert_equal [true]*5, values(rights(11))
    @rows << access_ban("banfilters",0,{"fid"=>2,"type"=>3,"filter"=>"synthetic"},false)
    assert_equal [nil]*5, values(rights(11))
    assert_includes rights(11)[:notes], :email_filter
    assert_equal [true,true,false,false,false], values(rights(nil))
    setting_value("emailkeep",1)
    assert_equal [true]*5, values(rights(11))
    @rows << access_ban("banfilters",0,{"fid"=>3,"type"=>1,"filter"=>"synthetic"},false)
    assert_equal [nil,nil,false,false,false], values(rights(nil))
    assert_includes rights(nil)[:notes], :ip_filter
  end

  test "missing or conflicting snapshot rows cannot create positive rights" do
    assert_equal [nil]*5, values(rights(99))
    assert_equal [nil]*5, values(rights(11,999))
    assert_equal [nil]*5, values(rights(11,22,tables: counts.merge("forumpermissions"=>1)))
    assert_includes rights(11,22,tables: counts.merge("forumpermissions"=>1))[:notes], :missing_evidence
    group_data(2)["canviewthreads"]=2
    assert_equal [true,nil,true,nil,true], values(rights(11))
    assert_includes rights(11)[:notes], :invalid_evidence
    group_data(2)["canviewthreads"]=1
    permission(22,2,"canview"=>0)
    permission(22,2,"canview"=>1)
    assert_equal [nil]*5, values(rights(11))
    assert_includes rights(11)[:notes], :invalid_evidence
  end

  test "missing settings, tree facts and membership coverage remain explicit" do
    @rows.reject! { |row| row.dig("data","name")=="boardclosed" }
    assert_equal [nil]*5, values(rights(11))
    assert_includes rights(11)[:notes], :missing_evidence
    @rows << setting("boardclosed",0)
    forum_data(22).delete("password_required")
    assert_equal [nil]*5, values(rights(11))
    forum_data(22)["password_required"]=0
    forum_data(22)["parentlist"]="22"
    assert_equal [nil]*5, values(rights(11))
    assert_includes rights(11)[:notes], :invalid_evidence
    forum_data(22)["parentlist"]="21,22"
    @rows.reject! { |row| row["table"]=="users" && row["member"]==12 && row["group"]==3 }
    assert_equal [nil]*5, values(rights(12))
    assert_equal [true]*5, values(rights(11))
  end

  test "strict numeric strings and display groups do not create implicit membership" do
    data=user_data(11)
    data["displaygroup"]=3
    group_data(2)["canpostthreads"]="0"
    group_data(3)["canpostthreads"]="1"
    assert_equal [true,true,false,true,true], values(rights(11))
    assert_equal [true]*5, values(rights(12))
    data["additionalgroups"]="3,unknown"
    assert_equal [nil]*5, values(rights(11))
    assert_includes rights(11)[:notes], :invalid_evidence
  end

  private

  def rights(member,forum=22,tables: counts)
    BoardMove::MybbAccessPreview.new(engine:"mybb18",rows:@rows,tables:tables).rights(member:member,forum:forum)
  end
  def values(result) = result.values_at(*KEYS)
  def counts
    result=BoardMove::MybbAccessPreview::TABLES.index_with(0)
    @rows.group_by { |row| row["table"] }.each do |table,rows|
      result[table]=table=="users" ? rows.map { |row| row["member"] }.uniq.size : rows.size
    end
    result["settings"]=100 # only the selected settings are archived
    result
  end
  def group(id,override={})
    {"type"=>"access_group","table"=>"usergroups","id"=>id,"name"=>"Group #{id}","data"=>DEFAULT.merge("gid"=>id).merge(override)}
  end
  def membership(uid,primary,additional=[])
    data={"uid"=>uid,"usergroup"=>primary,"additionalgroups"=>additional.join(","),"displaygroup"=>0,
      "moderateposts"=>0,"moderationtime"=>0,"suspendposting"=>0,"suspensiontime"=>0,"coppauser"=>0}
    [primary,*additional].map { |gid| {"type"=>"access_member","table"=>"users","member"=>uid,"group"=>gid,"active"=>true,"data"=>data} }
  end
  def forum(id,pid,parentlist,type:"f",open:1)
    {"type"=>"access_rule","table"=>"forums","forum"=>id,"group"=>0,"member"=>0,
      "data"=>{"fid"=>id,"pid"=>pid,"parentlist"=>parentlist,"type"=>type,"active"=>1,"open"=>open,"is_redirect"=>0,"password_required"=>0}}
  end
  def permission(fid,gid,override={})
    @permission_id+=1
    @rows << {"type"=>"access_rule","table"=>"forumpermissions","forum"=>fid,"group"=>gid,"member"=>0,
      "data"=>ALLOW.merge("pid"=>@permission_id,"fid"=>fid,"gid"=>gid,"canonlyviewownthreads"=>0,"canonlyreplyownthreads"=>0).merge(override)}
  end
  def setting(name,value) = {"type"=>"access_rule","table"=>"settings","forum"=>0,"group"=>0,"member"=>0,"data"=>{"name"=>name,"value"=>value}}
  def moderator(fid,id,isgroup) = {"type"=>"access_rule","table"=>"moderators","forum"=>fid,"group"=>0,"member"=>0,"data"=>{"fid"=>fid,"mid"=>id,"id"=>id,"isgroup"=>isgroup}}
  def access_ban(table,member,data,active) = {"type"=>"access_ban","table"=>table,"member"=>member,"starts"=>500,"ends"=>600,"active"=>active,"data"=>data}
  def group_data(id) = @rows.find { |row| row["table"]=="usergroups" && row["id"]==id }.fetch("data")
  def forum_data(id) = @rows.find { |row| row["table"]=="forums" && row["forum"]==id }.fetch("data")
  def user_data(id) = @rows.find { |row| row["table"]=="users" && row["member"]==id }.fetch("data")
  def setting_value(name,value) = @rows.find { |row| row.dig("data","name")==name }.fetch("data")["value"]=value
end
